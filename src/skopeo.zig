//! Skopeo-equivalent daemonless image operations: remote manifest/config
//! inspection and tag listing without layer downloads, multi-platform `copy`
//! and `sync` across registries, OCI layouts, `dir:` and archives, format
//! conversion, digest preservation, sigstore signing/verification and
//! selective remote deletion.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Bytes = []const u8;
const image = @import("image.zig");
const registry = @import("registry.zig");
const files = @import("files.zig");
const Content = @import("content.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const manifest_mod = @import("manifest.zig");
const trust = @import("trust.zig");
const transport = @import("transport.zig");

const dir_version = "Directory Transport Version: 1.1\n";
const oci_index_mime = "application/vnd.oci.image.index.v1+json";
const docker_list_mime = "application/vnd.docker.distribution.manifest.list.v2+json";
const oci_manifest_mime = "application/vnd.oci.image.manifest.v1+json";

pub const Kind = enum { docker, oci, oci_archive, docker_archive, dir, storage };

pub const Endpoint = struct {
    kind: Kind,
    path: Bytes,
    tag: ?Bytes = null,

    pub fn parse(raw: Bytes) !Endpoint {
        if (mem.cutPrefix(u8, raw, "docker://")) |rest| {
            if (rest.len == 0) return error.InvalidImageReference;
            return .{ .kind = .docker, .path = rest };
        }
        if (mem.cutPrefix(u8, raw, "containers-storage:")) |rest| {
            if (rest.len == 0) return error.InvalidImageReference;
            return .{ .kind = .storage, .path = rest };
        }
        inline for (.{
            .{ "oci-archive:", Kind.oci_archive },
            .{ "docker-archive:", Kind.docker_archive },
            .{ "oci:", Kind.oci },
            .{ "dir:", Kind.dir },
        }) |pair| {
            if (mem.cutPrefix(u8, raw, pair[0])) |rest| {
                if (rest.len == 0) return error.InvalidImageReference;
                if (pair[1] != .dir) {
                    if (mem.findScalar(u8, rest, ':')) |colon| {
                        if (colon > 0 and colon + 1 < rest.len) {
                            return .{ .kind = pair[1], .path = rest[0..colon], .tag = rest[colon + 1 ..] };
                        }
                    }
                }
                return .{ .kind = pair[1], .path = rest };
            }
        }
        return .{ .kind = .storage, .path = raw };
    }

    pub fn policyTransport(self: Endpoint) Bytes {
        return switch (self.kind) {
            .docker => "docker",
            .oci => "oci",
            .oci_archive => "oci-archive",
            .docker_archive => "docker-archive",
            .dir => "dir",
            .storage => "containers-storage",
        };
    }
};

pub fn dispatch(init: std.process.Init, sub: Bytes, args: []const Bytes) !u8 {
    if (eq(sub, "list-tags")) return listTags(init, args);
    if (eq(sub, "delete")) return deleteRemote(init, args);
    if (eq(sub, "referrers")) return referrersCmd(init, args);
    if (eq(sub, "attach")) return attachCmd(init, args);
    if (eq(sub, "copy")) return copyCmd(init, args);
    if (eq(sub, "sync")) return syncCmd(init, args);
    if (eq(sub, "keygen")) return trust.keygen(init, args);
    if (eq(sub, "sign")) return signCmd(init, args, true);
    if (eq(sub, "verify")) return signCmd(init, args, false);
    return error.Usage;
}

pub fn listTags(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    var quiet = @import("cli.zig").silent(init);
    var target: ?Bytes = null;
    for (args) |a| {
        if (eq(a, "--json")) continue;
        if (eq(a, "-q") or eq(a, "--quiet")) {
            quiet = true;
            continue;
        }
        if (!mem.startsWith(u8, a, "-") and target == null) target = a else return error.Usage;
    }
    const raw = mem.cutPrefix(u8, target orelse return error.Usage, "docker://") orelse target.?;
    const ref = try registry.Reference.parse(arena, raw);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    const tags = try client.listTags();
    if (quiet) {
        var out = Io.Writer.Allocating.init(arena);
        for (tags) |t| try out.writer.print("{s}\n", .{t});
        try Io.File.stdout().writeStreamingAll(init.io, out.written());
        return 0;
    }
    const repo_name = try arena.print("{s}/{s}", .{ ref.host, ref.repository });
    return files.json(init, .{ .Repository = repo_name, .Tags = tags });
}

const ResolvedRemote = struct { desc: image.Descriptor, raw: Bytes, doc: image.Document };

fn resolveRemoteIndex(
    arena: mem.Allocator,
    client: *registry.Client,
    entries: []const image.Descriptor,
    target: image.Platform,
    depth: u8,
) anyerror!ResolvedRemote {
    if (depth >= image.max_index_depth) return error.TooManyIndexLevels;
    for (entries) |entry| {
        const platform = entry.platform orelse continue;
        if (!platform.matches(target) or !image.Document.validManifest(entry.mediaType)) continue;
        const raw = if (try entry.decodeInlineData(arena, image.max_json)) |bytes| bytes else blk: {
            const sub = try client.get(.manifests, entry.digest, null, image.max_json);
            try sub.content.check(entry.digest, entry.size);
            const doc_check = try parseDoc(arena, sub.data);
            try image.verifyMediaType(sub.content_type, doc_check.mediaType);
            break :blk sub.data;
        };
        const sub_doc = try parseDoc(arena, raw);
        return .{ .desc = entry, .raw = raw, .doc = sub_doc };
    }
    for (entries) |entry| {
        if (!image.Document.validIndex(entry.mediaType)) continue;
        if (entry.platform) |p| if (!p.matches(target)) continue;
        const raw = if (try entry.decodeInlineData(arena, image.max_json)) |bytes| bytes else blk: {
            const sub = try client.get(.manifests, entry.digest, null, image.max_json);
            try sub.content.check(entry.digest, entry.size);
            const doc_check = try parseDoc(arena, sub.data);
            try image.verifyMediaType(sub.content_type, doc_check.mediaType);
            break :blk sub.data;
        };
        const sub_doc = try parseDoc(arena, raw);
        if (sub_doc.manifests) |nested| {
            return resolveRemoteIndex(arena, client, nested, target, depth + 1) catch |err| switch (err) {
                error.NoMatchingPlatform => continue,
                else => return err,
            };
        }
    }
    return error.NoMatchingPlatform;
}

fn pullRemoteEntry(store: *image.Store, client: *registry.Client, entry: image.Descriptor, depth: u8) anyerror!void {
    if (depth >= image.max_index_depth) return error.TooManyIndexLevels;
    if (!image.Document.validManifest(entry.mediaType) and !image.Document.validIndex(entry.mediaType)) return;
    const raw = if (try entry.decodeInlineData(store.arena, image.max_json)) |bytes| bytes else blk: {
        const sub = try client.get(.manifests, entry.digest, null, image.max_json);
        try sub.content.check(entry.digest, entry.size);
        break :blk sub.data;
    };
    try store.save(try store.blobPath(entry.digest), raw);
    const sub_doc = try store.document(raw);
    if (sub_doc.manifests) |nested| {
        for (nested) |child| try pullRemoteEntry(store, client, child, depth + 1);
        return;
    }
    store.target = null;
    const img = try store.inspect(entry.digest);
    for (img.layers) |l| try store.ensureLayer(l);
}

fn pullRemoteIndexForTarget(store: *image.Store, client: *registry.Client, entries: []const image.Descriptor, target: image.Platform, depth: u8) anyerror!image.Descriptor {
    if (depth >= image.max_index_depth) return error.TooManyIndexLevels;
    for (entries) |entry| {
        const platform = entry.platform orelse continue;
        if (!platform.matches(target) or !image.Document.validManifest(entry.mediaType)) continue;
        const raw = if (try entry.decodeInlineData(store.arena, image.max_json)) |bytes| bytes else blk: {
            const sub = try client.get(.manifests, entry.digest, null, image.max_json);
            try sub.content.check(entry.digest, entry.size);
            break :blk sub.data;
        };
        try store.save(try store.blobPath(entry.digest), raw);
        return entry;
    }
    for (entries) |entry| {
        if (!image.Document.validIndex(entry.mediaType)) continue;
        if (entry.platform) |p| if (!p.matches(target)) continue;
        const raw = if (try entry.decodeInlineData(store.arena, image.max_json)) |bytes| bytes else blk: {
            const sub = try client.get(.manifests, entry.digest, null, image.max_json);
            try sub.content.check(entry.digest, entry.size);
            break :blk sub.data;
        };
        try store.save(try store.blobPath(entry.digest), raw);
        const sub_doc = try store.document(raw);
        if (sub_doc.manifests) |nested| {
            return pullRemoteIndexForTarget(store, client, nested, target, depth + 1) catch |err| switch (err) {
                error.NoMatchingPlatform => continue,
                else => return err,
            };
        }
    }
    return error.NoMatchingPlatform;
}

pub fn inspectRemote(init: std.process.Init, raw_name: Bytes, platform: ?image.Platform, raw_mode: bool, config_only: bool) !u8 {
    const arena = init.arena.allocator();
    const stripped = mem.cutPrefix(u8, raw_name, "docker://") orelse raw_name;
    const ref = try registry.Reference.parse(arena, stripped);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    const top = try client.get(.manifests, ref.selector, null, image.max_json);
    if (raw_mode and platform == null and !config_only) {
        return files.stdout(init, "{s}\n", .{mem.trimEnd(u8, top.data, "\r\n")});
    }
    const top_digest: Bytes = try arena.dupe(u8, &top.content.digest);
    const top_doc = try parseDoc(arena, top.data);
    try image.verifyMediaType(top.content_type, top_doc.mediaType);
    var manifest_digest: Bytes = top_digest;
    var manifest_bytes = top.data;
    var doc = top_doc;
    if (top_doc.manifests) |entries| {
        const resolved = try resolveRemoteIndex(arena, &client, entries, platform orelse .{}, 0);
        manifest_digest = resolved.desc.digest;
        manifest_bytes = resolved.raw;
        doc = resolved.doc;
    }
    if (raw_mode and !config_only) {
        return files.stdout(init, "{s}\n", .{mem.trimEnd(u8, manifest_bytes, "\r\n")});
    }
    const cfg_desc = doc.config orelse return error.MissingConfig;
    const cfg_data = if (try cfg_desc.decodeInlineData(arena, image.max_json)) |bytes| bytes else blk: {
        const cfg_res = try client.get(.blobs, cfg_desc.digest, null, image.max_json);
        try cfg_res.content.check(cfg_desc.digest, cfg_desc.size);
        break :blk cfg_res.data;
    };
    if (config_only) {
        return files.stdout(init, "{s}\n", .{mem.trimEnd(u8, cfg_data, "\r\n")});
    }
    const parsed_cfg = try std.json.parseFromSliceLeaky(image.Config, arena, cfg_data, .{ .ignore_unknown_fields = true });
    var defaults = parsed_cfg.config orelse image.Defaults{};
    const env = defaults.Env orelse &.{};
    const keys = try arena.alloc(Bytes, env.len);
    for (env, keys) |v, *k| k.* = if (mem.cutScalar(u8, v, '=')) |kv| kv[0] else v;
    defaults.Env = null;
    const layers = doc.layers orelse return error.MissingLayers;
    return files.json(init, .{
        .Name = try arena.print("{s}/{s}", .{ ref.host, ref.repository }),
        .reference = try ref.canonical(arena),
        .Digest = top_digest,
        .digest = top_digest,
        .manifest_digest = manifest_digest,
        .config_digest = cfg_desc.digest,
        .Architecture = parsed_cfg.architecture,
        .Os = parsed_cfg.os,
        .platform = image.Platform{ .os = parsed_cfg.os, .architecture = parsed_cfg.architecture, .variant = parsed_cfg.variant },
        .Created = parsed_cfg.created,
        .Labels = defaults.Labels,
        .config = defaults,
        .environment_keys = keys,
        .layers = layers,
        .diff_ids = parsed_cfg.rootfs.diff_ids,
    });
}

fn parseDoc(arena: mem.Allocator, data: Bytes) !image.Document {
    const doc = try std.json.parseFromSliceLeaky(image.Document, arena, data, .{ .ignore_unknown_fields = true });
    if (doc.schemaVersion != 2) return error.UnsupportedSchema;
    return doc;
}

pub fn deleteRemote(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    var tag_only = false;
    var target: ?Bytes = null;
    for (args) |a| {
        if (eq(a, "--tag-only")) {
            tag_only = true;
            continue;
        }
        if (!mem.startsWith(u8, a, "-") and target == null) target = a else return error.Usage;
    }
    const raw = mem.cutPrefix(u8, target orelse return error.Usage, "docker://") orelse target.?;
    const ref = try registry.Reference.parse(arena, raw);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    const resolved = if (tag_only)
        ref.selector
    else if (mem.startsWith(u8, ref.selector, "sha256:"))
        ref.selector
    else
        (try client.headManifest(ref.selector)) orelse blk: {
            const fetched = try client.get(.manifests, ref.selector, null, image.max_json);
            break :blk try arena.dupe(u8, &fetched.content.digest);
        };
    const prev_subject: ?Bytes = if (!tag_only) blk: {
        const fetched = client.get(.manifests, resolved, null, image.max_json) catch break :blk null;
        const doc = std.json.parseFromSliceLeaky(image.Document, arena, fetched.data, .{ .ignore_unknown_fields = true }) catch break :blk null;
        break :blk if (doc.subject) |s| try arena.dupe(u8, s.digest) else null;
    } else null;
    try client.deleteManifest(resolved);
    if (prev_subject) |subj_digest| {
        const base = try arena.print("{s}/v2/{s}", .{ try cfg.url(arena), ref.repository });
        try manifest_mod.removeReferrerFromTagFallback(&client, base, subj_digest, resolved);
    }
    return files.stdout(init, "{s}\n", .{resolved});
}

fn referrersCmd(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    var artifact_type: ?Bytes = null;
    var target: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--artifact-type")) |v| {
            artifact_type = v;
        } else if (eq(args[i], "--json")) {
            continue;
        } else if (!mem.startsWith(u8, args[i], "-") and target == null) {
            target = args[i];
        } else return error.Usage;
    }
    const raw = mem.cutPrefix(u8, target orelse return error.Usage, "docker://") orelse target.?;
    const ref = try registry.Reference.parse(arena, raw);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    const subject_digest = if (mem.startsWith(u8, ref.selector, "sha256:"))
        ref.selector
    else
        (try client.headManifest(ref.selector)) orelse blk: {
            const fetched = try client.get(.manifests, ref.selector, null, image.max_json);
            break :blk try arena.dupe(u8, &fetched.content.digest);
        };
    const items = try manifest_mod.listReferrers(&client, subject_digest, artifact_type);
    const IndexOut = struct {
        schemaVersion: u8 = 2,
        mediaType: Bytes = oci_index_mime,
        manifests: []const image.Descriptor,
    };
    const out_json = try std.json.Stringify.valueAlloc(arena, IndexOut{ .manifests = items }, .{ .emit_null_optional_fields = false });
    return files.stdout(init, "{s}\n", .{out_json});
}

fn attachCmd(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    var artifact_type: ?Bytes = null;
    var annotations = std.json.ObjectMap.empty;
    var target: ?Bytes = null;
    var specs: std.ArrayList(Bytes) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--artifact-type")) |v| {
            if (v.len == 0) return error.Usage;
            artifact_type = v;
        } else if (try Options.value(args, &i, "--annotation")) |v| {
            const k, const val = mem.cutScalar(u8, v, '=') orelse return error.Usage;
            if (k.len == 0) return error.Usage;
            try annotations.put(arena, k, .{ .string = val });
        } else if (!mem.startsWith(u8, args[i], "-")) {
            if (target == null) target = args[i] else try specs.append(arena, args[i]);
        } else return error.Usage;
    }
    const art_type = artifact_type orelse return error.Usage;
    const raw = mem.cutPrefix(u8, target orelse return error.Usage, "docker://") orelse target.?;
    if (specs.items.len == 0) return error.Usage;

    const ref = try registry.Reference.parse(arena, raw);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    const base = try arena.print("{s}/v2/{s}", .{ try cfg.url(arena), ref.repository });

    const fetched = try client.get(.manifests, ref.selector, null, image.max_json);
    const target_doc = try parseDoc(arena, fetched.data);
    try image.verifyMediaType(fetched.content_type, target_doc.mediaType);
    const subj_digest = try arena.dupe(u8, &fetched.content.digest);

    const empty_desc = try trust.uploadBytes(&client, base, "{}");
    var layers: std.ArrayList(image.Descriptor) = .empty;
    for (specs.items) |item| {
        var path = item;
        var mime: Bytes = "application/octet-stream";
        if (mem.cutScalarLast(u8, item, ':')) |pair| {
            if (mem.findScalar(u8, pair[1], '/') != null) {
                path = pair[0];
                mime = pair[1];
            }
        }
        const f = try Dir.cwd().openFile(init.io, path, .{ .follow_symlinks = false });
        defer f.close(init.io);
        const st = try f.stat(init.io);
        if (st.kind != .file) return error.InvalidAttachmentFile;
        var r = f.reader(init.io, &.{});
        const hashed = try Content.copy(init.io, &r.interface, null, image.max_compressed);
        const digest = try arena.dupe(u8, &hashed.digest);
        _ = try @import("distribution.zig").uploadLocalFile(&client, base, f, hashed.size, digest, null);
        try layers.append(arena, .{ .mediaType = mime, .digest = digest, .size = hashed.size });
    }

    const att_manifest = .{
        .schemaVersion = @as(u8, 2),
        .mediaType = oci_manifest_mime,
        .artifactType = art_type,
        .config = .{ .mediaType = "application/vnd.oci.empty.v1+json", .digest = empty_desc.digest, .size = empty_desc.size },
        .layers = layers.items,
        .subject = image.Descriptor{
            .mediaType = target_doc.mediaType orelse oci_manifest_mime,
            .digest = subj_digest,
            .size = fetched.data.len,
        },
        .annotations = if (annotations.count() > 0) std.json.Value{ .object = annotations } else null,
    };
    const raw_att = try std.json.Stringify.valueAlloc(arena, att_manifest, .{ .emit_null_optional_fields = false });
    const att_digest = Content.hash(raw_att);
    try manifest_mod.putManifestChecked(&client, base, &att_digest, raw_att, oci_manifest_mime, &att_digest);
    return files.stdout(init, "{s}\n", .{&att_digest});
}

fn signCmd(init: std.process.Init, args: []const Bytes, signing: bool) !u8 {
    const arena = init.arena.allocator();
    var key_path: ?Bytes = null;
    var fulcio_url: ?Bytes = null;
    var oidc_token: ?Bytes = null;
    var oidc_token_file: ?Bytes = null;
    var cert_file: ?Bytes = null;
    var cert_chain_file: ?Bytes = null;
    var ca_roots_file: ?Bytes = null;
    var cert_identity: ?Bytes = null;
    var cert_identity_prefix: ?Bytes = null;
    var cert_oidc_issuer: ?Bytes = null;
    var gpg_key: ?Bytes = null;
    var gpg_homedir: ?Bytes = null;
    var gpg_keyring: ?Bytes = null;
    var gpg_id: ?Bytes = null;
    var target: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--key") orelse try Options.value(args, &i, "-k")) |v| {
            key_path = v;
        } else if (try Options.value(args, &i, "--fulcio-url")) |v| {
            fulcio_url = v;
        } else if (try Options.value(args, &i, "--oidc-token")) |v| {
            oidc_token = v;
        } else if (try Options.value(args, &i, "--oidc-token-file")) |v| {
            oidc_token_file = v;
        } else if (try Options.value(args, &i, "--cert")) |v| {
            cert_file = v;
        } else if (try Options.value(args, &i, "--cert-chain")) |v| {
            cert_chain_file = v;
        } else if (try Options.value(args, &i, "--ca-roots")) |v| {
            ca_roots_file = v;
        } else if (try Options.value(args, &i, "--cert-identity")) |v| {
            cert_identity = v;
        } else if (try Options.value(args, &i, "--cert-identity-prefix")) |v| {
            cert_identity_prefix = v;
        } else if (try Options.value(args, &i, "--cert-oidc-issuer")) |v| {
            cert_oidc_issuer = v;
        } else if (try Options.value(args, &i, "--gpg-key")) |v| {
            gpg_key = v;
        } else if (try Options.value(args, &i, "--gpg-homedir")) |v| {
            gpg_homedir = v;
        } else if (try Options.value(args, &i, "--gpg-keyring")) |v| {
            gpg_keyring = v;
        } else if (try Options.value(args, &i, "--gpg-id")) |v| {
            gpg_id = v;
        } else if (!mem.startsWith(u8, args[i], "-") and target == null) {
            target = args[i];
        } else return error.Usage;
    }
    const raw_ref = mem.cutPrefix(u8, target orelse return error.Usage, "docker://") orelse target.?;
    const ref = try registry.Reference.parse(arena, raw_ref);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    const digest = if (mem.startsWith(u8, ref.selector, "sha256:"))
        ref.selector
    else
        (try client.headManifest(ref.selector)) orelse blk: {
            const fetched = try client.get(.manifests, ref.selector, null, image.max_json);
            break :blk try arena.dupe(u8, &fetched.content.digest);
        };
    if (signing) {
        if (mem.startsWith(u8, ref.selector, "sha256:")) return error.TagRequired;
        const claimed = try arena.print("{s}/{s}:{s}", .{ trust.publicHost(ref.host), ref.repository, ref.selector });
        const env_tok = if (init.environ_map.get("SIGSTORE_ID_TOKEN")) |v| mem.trim(u8, v, " \t\r\n") else "";
        if (key_path != null and cert_file != null) {
            if (fulcio_url != null or gpg_key != null) return error.Usage;
            const pem = try files.readRegular(init, .cwd(), key_path.?, 65536);
            const kp = try trust.parsePrivateKey(arena, pem);
            const cert_pem = try files.readRegular(init, .cwd(), cert_file.?, 256 * 1024);
            const chain_pem = if (cert_chain_file) |ccf| try files.readRegular(init, .cwd(), ccf, 512 * 1024) else "";
            const att_digest = try trust.publishCertAttachment(init, &client, kp, cert_pem, chain_pem, claimed, digest);
            return files.stdout(init, "{s}\n", .{att_digest});
        }
        if (fulcio_url != null or oidc_token != null or oidc_token_file != null or (key_path == null and gpg_key == null and env_tok.len > 0)) {
            if (oidc_token != null and oidc_token_file != null) return error.Usage;
            const furl = fulcio_url orelse "https://fulcio.sigstore.dev";
            const tok = if (oidc_token) |t| t else if (oidc_token_file) |tf|
                mem.trim(u8, try files.readRegular(init, .cwd(), tf, 65536), " \t\r\n")
            else if (env_tok.len > 0)
                env_tok
            else
                return error.MissingOidcToken;
            if (tok.len == 0) return error.MissingOidcToken;
            const att_digest = try trust.publishKeylessAttachment(init, &client, furl, tok, claimed, digest);
            return files.stdout(init, "{s}\n", .{att_digest});
        }
        if (gpg_key) |gk| {
            const att_digest = try trust.publishGpgAttachment(init, &client, gk, gpg_homedir, claimed, digest);
            return files.stdout(init, "{s}\n", .{att_digest});
        }
        const key_file = key_path orelse return error.Usage;
        const pem = try files.readRegular(init, .cwd(), key_file, 65536);
        const kp = try trust.parsePrivateKey(arena, pem);
        const att_digest = try trust.publishAttachment(&client, kp, claimed, digest);
        return files.stdout(init, "{s}\n", .{att_digest});
    }
    if (cert_identity != null and cert_identity_prefix != null) return error.Usage;
    const want_id: ?@import("trust_x509.zig").Identity = if (cert_identity) |ci| blk: {
        if (ci.len == 0) return error.Usage;
        break :blk .{ .exact = ci };
    } else if (cert_identity_prefix) |cp| blk: {
        if (cp.len == 0) return error.Usage;
        break :blk .{ .prefix = cp };
    } else null;
    if (want_id != null or cert_oidc_issuer != null or cert_file != null) {
        if (cert_file == null and (want_id == null or cert_oidc_issuer == null)) return error.Usage;
        const cert_pem = if (cert_file) |cf| try files.readRegular(init, .cwd(), cf, 256 * 1024) else null;
        const chain_pem = if (cert_chain_file) |ccf| try files.readRegular(init, .cwd(), ccf, 512 * 1024) else null;
        try trust.verifyFulcioAttachment(init, &client, digest, cert_pem, chain_pem, ca_roots_file, null, want_id, cert_oidc_issuer, .{}, ref);
        return files.stdout(init, "{s}\n", .{digest});
    }
    if (gpg_keyring) |kr| {
        try trust.verifyGpgAttachment(init, &client, digest, kr, null, gpg_id, .{}, ref);
        return files.stdout(init, "{s}\n", .{digest});
    }
    const key_file = key_path orelse return error.Usage;
    const pem = try files.readRegular(init, .cwd(), key_file, 65536);
    const pub_key = try trust.parsePublicKey(arena, pem);
    try trust.verifyAttachment(&client, pub_key, digest, .{}, ref);
    return files.stdout(init, "{s}\n", .{digest});
}

const CopyOptions = struct {
    all: bool = false,
    preserve_digests: bool = false,
    format: ?image.Schema = null,
    platform: ?image.Platform = null,
    sign_key: ?Bytes = null,
    sign_by: ?Bytes = null,
    gpg_homedir: ?Bytes = null,
    remove_signatures: bool = false,
    policy: ?Bytes = null,
};

fn parseSchemaOption(v: Bytes) !image.Schema {
    if (eq(v, "oci")) return .oci;
    if (eq(v, "docker") or eq(v, "v2s2")) return .docker;
    return error.InvalidImageFormat;
}

pub fn copyCmd(init: std.process.Init, args: []const Bytes) !u8 {
    var opt: CopyOptions = .{};
    var src_raw: ?Bytes = null;
    var dst_raw: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "-a") or eq(a, "--all")) {
            opt.all = true;
        } else if (eq(a, "--preserve-digests")) {
            opt.preserve_digests = true;
        } else if (eq(a, "--remove-signatures")) {
            opt.remove_signatures = true;
        } else if (try Options.value(args, &i, "--format") orelse try Options.value(args, &i, "-f")) |v| {
            opt.format = try parseSchemaOption(v);
        } else if (try Options.value(args, &i, "--platform")) |v| {
            opt.platform = try image.Platform.parse(v);
        } else if (try Options.value(args, &i, "--sign-key") orelse try Options.value(args, &i, "--sign-by-sigstore-private-key")) |v| {
            opt.sign_key = v;
        } else if (try Options.value(args, &i, "--sign-by")) |v| {
            opt.sign_by = v;
        } else if (try Options.value(args, &i, "--gpg-homedir")) |v| {
            opt.gpg_homedir = v;
        } else if (try Options.value(args, &i, "--policy")) |v| {
            opt.policy = v;
        } else if (!mem.startsWith(u8, a, "-") and src_raw == null) {
            src_raw = a;
        } else if (!mem.startsWith(u8, a, "-") and dst_raw == null) {
            dst_raw = a;
        } else return error.Usage;
    }
    if (opt.all and opt.platform != null) return error.Usage;
    if (opt.sign_by != null and opt.sign_key != null) return error.Usage;
    const src = try Endpoint.parse(src_raw orelse return error.Usage);
    const dst = try Endpoint.parse(dst_raw orelse return error.Usage);
    const final_digest = try executeCopy(init, src, dst, opt);
    return files.stdout(init, "{s}\n", .{final_digest});
}

fn executeCopy(init: std.process.Init, src: Endpoint, dst: Endpoint, opt: CopyOptions) !Bytes {
    const arena = init.arena.allocator();
    const io = init.io;
    const stateless = src.kind != .storage and dst.kind != .storage;
    var stage_env = try init.environ_map.clone(arena);
    var stage_root: ?Bytes = null;
    if (stateless) {
        const run_base = try files.base(init, .runtime);
        const run_dir = try files.private(io, .cwd(), run_base);
        defer run_dir.close(io);
        const sub = try arena.print("copy-{s}", .{try files.nonce(init)});
        const created = try files.private(io, run_dir, sub);
        created.close(io);
        stage_root = try std.fs.path.join(arena, &.{ run_base, sub });
        try stage_env.put("XDG_CACHE_HOME", stage_root.?);
    }
    defer if (stage_root) |p| Dir.cwd().deleteTree(io, p) catch {};

    var sub_init = init;
    sub_init.environ_map = &stage_env;

    const imported = try ingestSource(sub_init, src, opt);
    var store = try @import("distribution.zig").local(sub_init, "local/stage:copy");
    defer store.close();
    store.target = null;

    const converted_digest = try applyFormatAndPreserveCheck(&store, imported.digest, opt);
    return emitDestination(sub_init, &store, src, dst, converted_digest, opt);
}

const Ingested = struct { digest: Bytes, src_ref: ?registry.Reference = null };

fn endpointPolicyScopes(init: std.process.Init, ep: Endpoint) ![]const Bytes {
    const arena = init.arena.allocator();
    var list: std.ArrayList(Bytes) = .empty;
    if (ep.kind == .storage) {
        if (registry.Reference.parse(arena, ep.path)) |r| {
            try list.append(arena, try arena.print("{s}/{s}{c}{s}", .{
                trust.publicHost(r.host),
                r.repository,
                if (mem.startsWith(u8, r.selector, "sha256:")) @as(u8, '@') else ':',
                r.selector,
            }));
            try list.append(arena, try r.canonical(arena));
            try list.append(arena, try arena.print("{s}/{s}", .{ trust.publicHost(r.host), r.repository }));
            try list.append(arena, r.repository);
        } else |_| {}
        try list.append(arena, ep.path);
        return list.items;
    }
    const clean = if (ep.path.len > 1) mem.trimEnd(u8, ep.path, "/") else ep.path;
    const real = Dir.cwd().realPathFileAlloc(init.io, clean, arena) catch null;
    if (ep.tag) |t| {
        try list.append(arena, try arena.print("{s}:{s}", .{ clean, t }));
        if (real) |rp| if (!eq(rp, clean)) try list.append(arena, try arena.print("{s}:{s}", .{ rp, t }));
    }
    try list.append(arena, clean);
    if (real) |rp| if (!eq(rp, clean)) try list.append(arena, rp);
    return list.items;
}

fn ingestSource(init: std.process.Init, src: Endpoint, opt: CopyOptions) !Ingested {
    const arena = init.arena.allocator();
    switch (src.kind) {
        .docker => {
            const ref = try registry.Reference.parse(arena, src.path);
            const need_sig = try trust.precheckPolicy(init, opt.policy, "docker", ref, &.{});
            const cfg = try @import("auth.zig").config(init, ref.host);
            var client = registry.Client.init(init, ref, cfg);
            defer client.http.deinit();
            const top = try client.get(.manifests, ref.selector, null, image.max_json);
            const top_digest = try arena.dupe(u8, &top.content.digest);
            if (mem.startsWith(u8, ref.selector, "sha256:") and !eq(ref.selector, top_digest)) return error.DigestMismatch;

            var store = try image.Store.open(init, src.path, .always);
            defer store.close();
            store.publish_reference = false;
            store.quiet = true;
            const doc = try store.document(top.data);
            const saved_client = store.client;
            store.client = client;
            defer store.client = saved_client;
            const selected_entry: ?image.Descriptor = if (doc.manifests) |entries|
                (if (opt.all) null else try pullRemoteIndexForTarget(&store, &client, entries, opt.platform orelse image.Platform{}, 0))
            else
                null;
            if (need_sig) {
                try trust.verifyPolicy(
                    init,
                    opt.policy,
                    "docker",
                    ref,
                    &client,
                    top_digest,
                    if (selected_entry) |sel| sel.digest else null,
                    &.{},
                );
            }
            try store.save(try store.blobPath(top_digest), top.data);
            if (doc.manifests) |entries| {
                if (opt.all) {
                    for (entries) |entry| {
                        try pullRemoteEntry(&store, &client, entry, 0);
                    }
                    return .{ .digest = top_digest, .src_ref = ref };
                }
                const selected = selected_entry.?;
                store.target = opt.platform orelse image.Platform{};
                const img = try store.inspect(selected.digest);
                for (img.layers) |l| try store.ensureLayer(l);
                return .{ .digest = img.manifest_digest, .src_ref = ref };
            }
            store.target = opt.platform;
            const img = try store.inspect(top_digest);
            for (img.layers) |l| try store.ensureLayer(l);
            return .{ .digest = img.manifest_digest, .src_ref = ref };
        },
        .storage => {
            _ = try trust.precheckPolicy(init, opt.policy, "containers-storage", null, try endpointPolicyScopes(init, src));
            var store = try @import("distribution.zig").local(init, src.path);
            defer store.close();
            if (opt.all and opt.platform == null) {
                const ref = try registry.Reference.parse(arena, src.path);
                const digest = if (mem.startsWith(u8, ref.selector, "sha256:")) ref.selector else blk: {
                    const canonical = try ref.canonical(arena);
                    const key = Content.hash(canonical);
                    break :blk try store.dir.readFileAlloc(init.io, try arena.print("refs/{s}", .{key[7..]}), arena, .limited(72));
                };
                return .{ .digest = digest };
            }
            store.target = opt.platform orelse image.Platform{};
            const img = try store.resolve();
            return .{ .digest = img.manifest_digest };
        },
        .oci, .oci_archive, .docker_archive => {
            _ = try trust.precheckPolicy(init, opt.policy, src.policyTransport(), null, try endpointPolicyScopes(init, src));
            const target_plat: ?image.Platform = if (opt.all) null else (opt.platform orelse image.Platform{});
            const digest = try transport.loadIntoStore(init, src.path, src.tag, target_plat);
            return .{ .digest = digest };
        },
        .dir => {
            _ = try trust.precheckPolicy(init, opt.policy, "dir", null, try endpointPolicyScopes(init, src));
            return .{ .digest = try ingestDir(init, src.path, opt) };
        },
    }
}

fn ingestDir(init: std.process.Init, dir_path: Bytes, opt: CopyOptions) !Bytes {
    const io = init.io;
    const src_dir = try Dir.cwd().openDir(io, dir_path, .{ .follow_symlinks = false });
    defer src_dir.close(io);
    var store = try image.Store.open(init, "local/dir-in", .never);
    defer store.close();
    store.target = null;
    store.publish_reference = false;
    const raw_man = try files.readRegular(init, src_dir, "manifest.json", image.max_json);
    const doc = try store.document(raw_man);
    const top_desc = try store.put(doc.mediaType orelse oci_manifest_mime, raw_man);
    if (doc.manifests) |entries| {
        if (opt.all) {
            for (entries) |entry| try ingestDirSingle(init, src_dir, &store, entry.digest, true);
            return top_desc.digest;
        }
        const selected = try image.Document.select(entries, opt.platform orelse image.Platform{});
        try ingestDirSingle(init, src_dir, &store, selected.digest, true);
        return selected.digest;
    }
    try ingestDirSingle(init, src_dir, &store, top_desc.digest, false);
    return top_desc.digest;
}

fn ingestDirSingle(init: std.process.Init, src_dir: Dir, store: *image.Store, digest: Bytes, sub_manifest: bool) !void {
    const arena = store.arena;
    if (sub_manifest) {
        const sub_name = try arena.print("{s}.manifest.json", .{digest[7..]});
        const sub_raw = try files.readRegular(init, src_dir, sub_name, image.max_json);
        const put = try store.put(oci_manifest_mime, sub_raw);
        if (!eq(put.digest, digest)) return error.DigestMismatch;
    }
    const raw = try store.metadata(.manifests, digest, null);
    const doc = try store.document(raw);
    const cfg = doc.config orelse return error.MissingConfig;
    try copyDirBlob(src_dir, store, cfg, image.max_json);
    const img = try store.inspect(digest);
    for (img.layers) |l| try copyDirBlob(src_dir, store, l, image.max_compressed);
    try @import("unpacked.zig").verify(store, img);
}

fn copyDirBlob(src_dir: Dir, store: *image.Store, expected: image.Descriptor, limit: usize) !void {
    const fd = try std.posix.openat(src_dir.handle, expected.digest[7..], .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0);
    const f = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer f.close(store.io);
    const st = try f.stat(store.io);
    if (st.kind != .file or st.size != expected.size or st.size > limit) return error.SizeMismatch;
    const put = try store.putFile(expected.mediaType, f, limit);
    if (!eq(put.digest, expected.digest)) return error.DigestMismatch;
}

fn applyFormatAndPreserveCheck(store: *image.Store, digest: Bytes, opt: CopyOptions) !Bytes {
    const schema = opt.format orelse return digest;
    const raw = try store.metadata(.manifests, digest, null);
    const doc = try store.document(raw);
    if (doc.manifests) |entries| {
        const index_mime: Bytes = if (schema == .oci) oci_index_mime else docker_list_mime;
        var out_entries = try store.arena.alloc(image.Descriptor, entries.len);
        var changed = !eq(doc.mediaType orelse oci_index_mime, index_mime);
        for (entries, 0..) |entry, idx| {
            const conv = try manifest_mod.convertManifest(store, entry.digest, schema);
            if (!eq(conv.img.manifest_digest, entry.digest)) changed = true;
            out_entries[idx] = .{
                .mediaType = conv.mime,
                .digest = conv.img.manifest_digest,
                .size = conv.raw.len,
                .platform = entry.platform orelse conv.img.platform,
            };
        }
        if (!changed) return digest;
        if (opt.preserve_digests) return error.CannotPreserveDigest;
        const payload = try std.json.Stringify.valueAlloc(store.arena, .{
            .schemaVersion = @as(u8, 2),
            .mediaType = index_mime,
            .manifests = out_entries,
        }, .{ .emit_null_optional_fields = false });
        return (try store.put(index_mime, payload)).digest;
    }
    const conv = try manifest_mod.convertManifest(store, digest, schema);
    if (!eq(conv.img.manifest_digest, digest) and opt.preserve_digests) return error.CannotPreserveDigest;
    return conv.img.manifest_digest;
}

fn emitDestination(init: std.process.Init, store: *image.Store, src: Endpoint, dst: Endpoint, digest: Bytes, opt: CopyOptions) !Bytes {
    const arena = store.arena;
    switch (dst.kind) {
        .docker => {
            const dst_ref = try registry.Reference.parse(arena, dst.path);
            if (mem.startsWith(u8, dst_ref.selector, "sha256:") and !eq(dst_ref.selector, digest)) return error.DigestMismatch;
            const push_ref = if (mem.startsWith(u8, dst_ref.selector, "sha256:"))
                registry.Reference{ .host = dst_ref.host, .repository = dst_ref.repository, .selector = digest }
            else
                dst_ref;
            const mount_from: ?Bytes = if (src.kind == .docker) blk: {
                const src_ref = registry.Reference.parse(arena, src.path) catch break :blk null;
                if (eq(src_ref.host, dst_ref.host) and !eq(src_ref.repository, dst_ref.repository)) break :blk src_ref.repository;
                break :blk null;
            } else null;
            try pushQuiet(init, store, digest, push_ref, mount_from);
            if (opt.sign_by) |gpg_id| {
                if (mem.startsWith(u8, dst_ref.selector, "sha256:")) return error.TagRequired;
                const cfg = try @import("auth.zig").config(init, dst_ref.host);
                var client = registry.Client.init(init, dst_ref, cfg);
                defer client.http.deinit();
                const claimed = try arena.print("{s}/{s}:{s}", .{ trust.publicHost(dst_ref.host), dst_ref.repository, dst_ref.selector });
                _ = try trust.publishGpgAttachment(init, &client, gpg_id, opt.gpg_homedir, claimed, digest);
            } else if (opt.sign_key) |key_file| {
                if (mem.startsWith(u8, dst_ref.selector, "sha256:")) return error.TagRequired;
                const pem = try files.readRegular(init, .cwd(), key_file, 65536);
                const kp = try trust.parsePrivateKey(arena, pem);
                const cfg = try @import("auth.zig").config(init, dst_ref.host);
                var client = registry.Client.init(init, dst_ref, cfg);
                defer client.http.deinit();
                const claimed = try arena.print("{s}/{s}:{s}", .{ trust.publicHost(dst_ref.host), dst_ref.repository, dst_ref.selector });
                _ = try trust.publishAttachment(&client, kp, claimed, digest);
            } else if (!opt.remove_signatures and src.kind == .docker) {
                try copyRegistrySignatures(init, store, src.path, dst_ref, digest);
            }
            return digest;
        },
        .storage => {
            const ref = try registry.Reference.parse(arena, dst.path);
            try store.tag(ref, digest);
            return digest;
        },
        .oci => {
            try emitOciLayout(init, store, dst.path, dst.tag, digest);
            return digest;
        },
        .oci_archive, .docker_archive => {
            const ref_str = if (dst.tag) |t|
                (if (mem.findAny(u8, t, ":/") != null) t else try arena.print("local/export:{s}", .{t}))
            else
                "local/export:latest";
            const temp_ref = try registry.Reference.parse(arena, ref_str);
            const display = try temp_ref.canonical(arena);
            try transport.saveDigest(init, store, digest, display, dst.path, dst.kind == .docker_archive);
            return digest;
        },
        .dir => {
            try emitDir(init, store, dst.path, digest);
            return digest;
        },
    }
}

fn pushQuiet(init: std.process.Init, store: *image.Store, top_digest: Bytes, dest_ref: registry.Reference, mount_from: ?Bytes) !void {
    const arena = store.arena;
    const cfg = try @import("auth.zig").config(init, dest_ref.host);
    store.client = registry.Client.init(init, dest_ref, cfg);
    const base = try arena.print("{s}/v2/{s}", .{ try cfg.url(arena), dest_ref.repository });
    const top_raw = try store.metadata(.manifests, top_digest, null);
    const top_doc = try store.document(top_raw);
    if (top_doc.manifests) |entries| {
        for (entries) |entry| {
            var reader = store.*;
            reader.target = null;
            const img = try reader.inspect(entry.digest);
            const m_raw = try reader.metadata(.manifests, img.manifest_digest, null);
            const m_doc = try reader.document(m_raw);
            _ = try @import("distribution.zig").uploadBlobFrom(store, base, m_doc.config.?, mount_from);
            for (img.layers) |l| _ = try @import("distribution.zig").uploadBlobFrom(store, base, l, mount_from);
            try manifest_mod.putManifestChecked(&store.client.?, base, img.manifest_digest, m_raw, m_doc.mediaType orelse oci_manifest_mime, img.manifest_digest);
        }
        try manifest_mod.putManifestChecked(&store.client.?, base, dest_ref.selector, top_raw, top_doc.mediaType orelse oci_index_mime, top_digest);
        return;
    }
    var reader = store.*;
    reader.target = null;
    const img = try reader.inspect(top_digest);
    const m_raw = try reader.metadata(.manifests, img.manifest_digest, null);
    const m_doc = try reader.document(m_raw);
    _ = try @import("distribution.zig").uploadBlobFrom(store, base, m_doc.config.?, mount_from);
    for (img.layers) |l| _ = try @import("distribution.zig").uploadBlobFrom(store, base, l, mount_from);
    try manifest_mod.putManifestChecked(&store.client.?, base, dest_ref.selector, m_raw, m_doc.mediaType orelse oci_manifest_mime, img.manifest_digest);
}

fn copySingleSignature(arena: mem.Allocator, src_client: *registry.Client, dst_client: *registry.Client, dst_base: Bytes, digest: Bytes) !void {
    try Content.validate(digest);
    const sig_tag = try arena.print("sha256-{s}.sig", .{digest[7..]});
    const att_man = src_client.get(.manifests, sig_tag, null, 256 * 1024) catch |err| switch (err) {
        error.RegistryObjectNotFound => return,
        else => return err,
    };
    const doc = try std.json.parseFromSliceLeaky(image.Document, arena, att_man.data, .{ .ignore_unknown_fields = true });
    if (doc.config) |c_desc| {
        try Content.validate(c_desc.digest);
        const c_blob = try src_client.get(.blobs, c_desc.digest, null, 65536);
        try c_blob.content.check(c_desc.digest, c_desc.size);
        _ = try trust.uploadBytes(dst_client, dst_base, c_blob.data);
    }
    if (doc.layers) |layers| {
        if (layers.len > 64) return error.TooManySignatures;
        for (layers) |l_desc| {
            try Content.validate(l_desc.digest);
            const l_blob = try src_client.get(.blobs, l_desc.digest, null, 65536);
            try l_blob.content.check(l_desc.digest, l_desc.size);
            _ = try trust.uploadBytes(dst_client, dst_base, l_blob.data);
        }
    }
    const uri = try std.Uri.parse(try arena.print("{s}/manifests/{s}", .{ dst_base, sig_tag }));
    const put = try dst_client.request(.PUT, uri, .{ .data = att_man.data }, doc.mediaType orelse oci_manifest_mime, false);
    if (put.status != .created) return error.RegistryManifestUploadFailed;
}

fn copyRegistrySignatures(init: std.process.Init, store: *image.Store, src_raw: Bytes, dst_ref: registry.Reference, digest: Bytes) !void {
    const arena = init.arena.allocator();
    const src_ref = try registry.Reference.parse(arena, src_raw);
    const src_cfg = try @import("auth.zig").config(init, src_ref.host);
    var src_client = registry.Client.init(init, src_ref, src_cfg);
    defer src_client.http.deinit();
    const dst_cfg = try @import("auth.zig").config(init, dst_ref.host);
    var dst_client = registry.Client.init(init, dst_ref, dst_cfg);
    defer dst_client.http.deinit();
    const dst_base = try arena.print("{s}/v2/{s}", .{ try dst_cfg.url(arena), dst_ref.repository });

    const top_raw = try store.metadata(.manifests, digest, null);
    const top_doc = try store.document(top_raw);
    if (top_doc.manifests) |entries| {
        for (entries) |entry| {
            try copySingleSignature(arena, &src_client, &dst_client, dst_base, entry.digest);
        }
    }
    try copySingleSignature(arena, &src_client, &dst_client, dst_base, digest);
}

const LayoutAnnotations = struct {
    @"org.opencontainers.image.ref.name": ?Bytes = null,
};

const LayoutDescriptor = struct {
    mediaType: Bytes,
    digest: Bytes,
    size: usize,
    platform: ?image.Platform = null,
    annotations: ?LayoutAnnotations = null,
};

const LayoutIndex = struct {
    schemaVersion: u8 = 2,
    mediaType: Bytes = oci_index_mime,
    manifests: []const LayoutDescriptor,
};

fn emitOciLayoutBlobs(io: Io, store: *image.Store, blobs_dir: Dir, digest: Bytes, seen: *std.StringHashMap(void)) !void {
    var reader = store.*;
    reader.target = null;
    const img = try reader.inspect(digest);
    if (!(try seen.getOrPut(img.manifest_digest)).found_existing) {
        const m_raw = try reader.metadata(.manifests, img.manifest_digest, null);
        try files.atomic(io, blobs_dir, img.manifest_digest[7..], m_raw);
    }
    if (!(try seen.getOrPut(img.config_digest)).found_existing) {
        try copyCacheBlobToDir(io, store, blobs_dir, img.config_digest);
    }
    for (img.layers) |l| {
        if ((try seen.getOrPut(l.digest)).found_existing) continue;
        try copyCacheBlobToDir(io, store, blobs_dir, l.digest);
    }
}

fn populateOciLayoutDir(io: Io, store: *image.Store, out_dir: Dir, digest: Bytes, tag: ?Bytes, existing_entries: []const LayoutDescriptor) !void {
    const arena = store.arena;
    try files.atomic(io, out_dir, "oci-layout", "{\"imageLayoutVersion\":\"1.0.0\"}\n");
    const blobs_dir = try files.private(io, out_dir, "blobs/sha256");
    defer blobs_dir.close(io);

    const top_raw = try store.metadata(.manifests, digest, null);
    const top_doc = try store.document(top_raw);
    var seen = std.StringHashMap(void).init(arena);
    _ = try seen.put(digest, {});
    try files.atomic(io, blobs_dir, digest[7..], top_raw);
    var item_plat: ?image.Platform = null;
    if (top_doc.manifests) |entries| {
        for (entries) |entry| try emitOciLayoutBlobs(io, store, blobs_dir, entry.digest, &seen);
    } else {
        var reader = store.*;
        reader.target = null;
        item_plat = (try reader.inspect(digest)).platform;
        try emitOciLayoutBlobs(io, store, blobs_dir, digest, &seen);
    }

    var merged: std.ArrayList(LayoutDescriptor) = .empty;
    for (existing_entries) |prev| {
        if (tag) |t| {
            const prev_tag = if (prev.annotations) |a| a.@"org.opencontainers.image.ref.name" else null;
            if (prev_tag != null and eq(prev_tag.?, t)) continue;
        }
        try merged.append(arena, prev);
    }
    try merged.append(arena, .{
        .mediaType = top_doc.mediaType orelse (if (top_doc.manifests != null) oci_index_mime else oci_manifest_mime),
        .digest = digest,
        .size = top_raw.len,
        .platform = if (top_doc.manifests == null and tag == null) item_plat else null,
        .annotations = if (tag) |t| .{ .@"org.opencontainers.image.ref.name" = t } else null,
    });
    const idx_bytes = try std.json.Stringify.valueAlloc(arena, LayoutIndex{ .manifests = merged.items }, .{ .emit_null_optional_fields = false });
    try files.atomic(io, out_dir, "index.json", idx_bytes);
}

fn emitOciLayout(init: std.process.Init, store: *image.Store, path: Bytes, tag: ?Bytes, digest: Bytes) !void {
    const io = init.io;
    const arena = store.arena;
    const parent = try files.outputParent(init, path, true);
    defer parent.close(io);
    const name = std.fs.path.basename(path);

    if (parent.openDir(io, name, .{ .follow_symlinks = false })) |existing| {
        defer existing.close(io);
        const lay_raw = files.readRegular(init, existing, "oci-layout", 4096) catch return error.PathAlreadyExists;
        const ver = std.json.parseFromSliceLeaky(struct { imageLayoutVersion: Bytes }, arena, lay_raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidLayout;
        if (!eq(ver.imageLayoutVersion, "1.0.0")) return error.InvalidLayout;
        const idx_raw = try files.readRegular(init, existing, "index.json", image.max_json);
        const parsed = std.json.parseFromSliceLeaky(LayoutIndex, arena, idx_raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidLayout;
        try populateOciLayoutDir(io, store, existing, digest, tag, parsed.manifests);
        return;
    } else |err| if (err != error.FileNotFound) return err;

    const stage = try arena.print("{s}.partial-{s}", .{ name, try files.nonce(init) });
    try parent.createDir(io, stage, .fromMode(0o700));
    errdefer parent.deleteTree(io, stage) catch {};
    const out = try parent.openDir(io, stage, .{ .follow_symlinks = false });
    defer out.close(io);
    try populateOciLayoutDir(io, store, out, digest, tag, &.{});
    try parent.renamePreserve(stage, parent, name, io);
}

fn verifyOverwritableDir(io: Io, parent: Dir, name: Bytes) !bool {
    const existing = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer existing.close(io);
    if (existing.access(io, "version", .{})) |_| return true else |_| {}
    if (existing.access(io, "manifest.json", .{})) |_| return true else |_| {}
    var it = existing.iterate();
    if ((try it.next(io)) != null) return error.PathAlreadyExists;
    return true;
}

fn emitDir(init: std.process.Init, store: *image.Store, path: Bytes, digest: Bytes) !void {
    const io = init.io;
    const parent = try files.outputParent(init, path, true);
    defer parent.close(io);
    const name = std.fs.path.basename(path);
    const parent_real = try parent.realPathFileAlloc(io, ".", store.arena);
    const dest_real = try std.fs.path.join(store.arena, &.{ parent_real, name });
    const cwd_real = try Dir.cwd().realPathFileAlloc(io, ".", store.arena);
    if (eq(cwd_real, dest_real) or mem.startsWith(u8, cwd_real, try store.arena.print("{s}/", .{dest_real}))) {
        return error.InvalidHostPath;
    }
    const existed = try verifyOverwritableDir(io, parent, name);
    const stage = try store.arena.print("{s}.partial-{s}", .{ name, try files.nonce(init) });
    try parent.createDir(io, stage, .fromMode(0o700));
    errdefer parent.deleteTree(io, stage) catch {};
    const out = try parent.openDir(io, stage, .{ .follow_symlinks = false });
    defer out.close(io);

    try files.atomic(io, out, "version", dir_version);
    const top_raw = try store.metadata(.manifests, digest, null);
    try files.atomic(io, out, "manifest.json", top_raw);
    const top_doc = try store.document(top_raw);
    var seen = std.StringHashMap(void).init(store.arena);
    if (top_doc.manifests) |entries| {
        for (entries) |entry| {
            const m_raw = try store.metadata(.manifests, entry.digest, null);
            try files.atomic(io, out, try store.arena.print("{s}.manifest.json", .{entry.digest[7..]}), m_raw);
            try emitDirSingleBlobs(io, store, out, entry.digest, &seen);
        }
    } else {
        try emitDirSingleBlobs(io, store, out, digest, &seen);
    }
    if (existed) try parent.deleteTree(io, name);
    try parent.renamePreserve(stage, parent, name, io);
}

fn emitDirSingleBlobs(io: Io, store: *image.Store, out: Dir, digest: Bytes, seen: *std.StringHashMap(void)) !void {
    var reader = store.*;
    reader.target = null;
    const img = try reader.inspect(digest);
    if (!(try seen.getOrPut(img.config_digest)).found_existing) {
        try copyCacheBlobToDir(io, store, out, img.config_digest);
    }
    for (img.layers) |l| {
        if ((try seen.getOrPut(l.digest)).found_existing) continue;
        try copyCacheBlobToDir(io, store, out, l.digest);
    }
}

fn copyCacheBlobToDir(io: Io, store: *image.Store, out: Dir, digest: Bytes) !void {
    const src = try store.dir.openFile(io, try store.blobPath(digest), .{ .follow_symlinks = false });
    defer src.close(io);
    var dst = try out.createFileAtomic(io, digest[7..], .{ .replace = true, .permissions = .fromMode(0o600) });
    defer dst.deinit(io);
    var r = src.reader(io, &.{});
    var buf: [16384]u8 = undefined;
    var w = dst.file.writer(io, &buf);
    const sz = try r.getSize();
    if (try w.interface.sendFileAll(&r, .limited(sz)) != sz) return error.SizeMismatch;
    try w.interface.flush();
    try dst.replace(io);
}

const SyncType = enum { docker, oci, dir };

const sync_dir_limit: u32 = 4096;

pub fn syncCmd(init: std.process.Init, args: []const Bytes) !u8 {
    var opt: CopyOptions = .{};
    var src_type: ?SyncType = null;
    var dst_type: ?SyncType = null;
    var scoped = false;
    var src_arg: ?Bytes = null;
    var dst_arg: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "-a") or eq(a, "--all")) {
            opt.all = true;
        } else if (eq(a, "--preserve-digests")) {
            opt.preserve_digests = true;
        } else if (eq(a, "--remove-signatures")) {
            opt.remove_signatures = true;
        } else if (eq(a, "--scoped")) {
            scoped = true;
        } else if (try Options.value(args, &i, "--src") orelse try Options.value(args, &i, "-s")) |v| {
            src_type = std.meta.stringToEnum(SyncType, v) orelse return error.InvalidSyncTransport;
        } else if (try Options.value(args, &i, "--dest") orelse try Options.value(args, &i, "-d")) |v| {
            dst_type = std.meta.stringToEnum(SyncType, v) orelse return error.InvalidSyncTransport;
        } else if (try Options.value(args, &i, "--format") orelse try Options.value(args, &i, "-f")) |v| {
            opt.format = try parseSchemaOption(v);
        } else if (try Options.value(args, &i, "--sign-key") orelse try Options.value(args, &i, "--sign-by-sigstore-private-key")) |v| {
            opt.sign_key = v;
        } else if (try Options.value(args, &i, "--sign-by")) |v| {
            opt.sign_by = v;
        } else if (try Options.value(args, &i, "--gpg-homedir")) |v| {
            opt.gpg_homedir = v;
        } else if (try Options.value(args, &i, "--policy")) |v| {
            opt.policy = v;
        } else if (!mem.startsWith(u8, a, "-") and src_arg == null) {
            src_arg = a;
        } else if (!mem.startsWith(u8, a, "-") and dst_arg == null) {
            dst_arg = a;
        } else return error.Usage;
    }
    const st = src_type orelse return error.Usage;
    const dt = dst_type orelse return error.Usage;
    if (opt.sign_by != null and opt.sign_key != null) return error.Usage;
    const source = src_arg orelse return error.Usage;
    const dest = dst_arg orelse return error.Usage;
    const count = switch (st) {
        .docker => try syncDocker(init, source, dt, dest, scoped, opt),
        .dir, .oci => try syncLocal(init, st, source, dt, dest, scoped, opt),
    };
    return files.stdout(init, "Synced {d} images\n", .{count});
}

fn syncDocker(
    init: std.process.Init,
    source: Bytes,
    dt: SyncType,
    dest: Bytes,
    scoped: bool,
    opt: CopyOptions,
) !usize {
    std.debug.assert(source.len > 0);
    std.debug.assert(dest.len > 0);
    const arena = init.arena.allocator();
    const clean_src = mem.cutPrefix(u8, source, "docker://") orelse source;
    const ref = try registry.Reference.parse(arena, clean_src);
    const repo_base = std.fs.path.basename(ref.repository);
    const prefix = if (scoped) try arena.print("{s}/{s}", .{ ref.host, ref.repository }) else repo_base;
    if (mem.startsWith(u8, ref.selector, "sha256:")) {
        const s_ep = Endpoint{ .kind = .docker, .path = try arena.print("{s}/{s}@{s}", .{ ref.host, ref.repository, ref.selector }) };
        const d_ep = try syncDestEndpoint(arena, init.io, dt, dest, prefix, ref.selector);
        _ = try executeCopy(init, s_ep, d_ep, opt);
        return 1;
    }
    const after_host = if (mem.cutScalar(u8, clean_src, '/')) |p| p[1] else clean_src;
    const explicit_tag = mem.findScalar(u8, after_host, ':') != null;
    const tags: []const Bytes = if (explicit_tag) &.{ref.selector} else blk: {
        const cfg = try @import("auth.zig").config(init, ref.host);
        var client = registry.Client.init(init, ref, cfg);
        defer client.http.deinit();
        break :blk try client.listTags();
    };
    var count: usize = 0;
    for (tags) |tag| {
        if (!explicit_tag and mem.startsWith(u8, tag, "sha256-") and mem.endsWith(u8, tag, ".sig")) continue;
        const s_ep = Endpoint{ .kind = .docker, .path = try arena.print("{s}/{s}:{s}", .{ ref.host, ref.repository, tag }) };
        const d_ep = try syncDestEndpoint(arena, init.io, dt, dest, prefix, tag);
        _ = try executeCopy(init, s_ep, d_ep, opt);
        count += 1;
    }
    return count;
}

fn syncOciSingle(
    init: std.process.Init,
    parent: Dir,
    source: Bytes,
    dt: SyncType,
    dest: Bytes,
    opt: CopyOptions,
) !usize {
    std.debug.assert(source.len > 0);
    std.debug.assert(dest.len > 0);
    const arena = init.arena.allocator();
    const name = std.fs.path.basename(mem.trimEnd(u8, source, "/"));
    const parts = mem.cutScalarLast(u8, name, ':');
    if (parts == null) {
        const idx_raw = try files.readRegular(init, parent, "index.json", image.max_json);
        const parsed = std.json.parseFromSliceLeaky(LayoutIndex, arena, idx_raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidLayout;
        var count: usize = 0;
        for (parsed.manifests) |m| {
            const ref_name = if (m.annotations) |a| a.@"org.opencontainers.image.ref.name" orelse continue else continue;
            if (ref_name.len == 0) continue;
            const ref_parts = mem.cutScalarLast(u8, ref_name, ':');
            const repo_part = if (ref_parts) |rp| rp[0] else name;
            const tag_part = if (ref_parts) |rp| rp[1] else ref_name;
            const s_ep = Endpoint{ .kind = .oci, .path = source, .tag = ref_name };
            const d_ep = try syncDestEndpoint(arena, init.io, dt, dest, repo_part, tag_part);
            _ = try executeCopy(init, s_ep, d_ep, opt);
            count += 1;
        }
        if (count > 0) return count;
    }
    const repo_part = if (parts) |p| p[0] else name;
    const tag_part = if (parts) |p| p[1] else "latest";
    const s_ep = Endpoint{ .kind = .oci, .path = source };
    const d_ep = try syncDestEndpoint(arena, init.io, dt, dest, repo_part, tag_part);
    _ = try executeCopy(init, s_ep, d_ep, opt);
    return 1;
}

fn syncLocal(
    init: std.process.Init,
    st: SyncType,
    source: Bytes,
    dt: SyncType,
    dest: Bytes,
    scoped: bool,
    opt: CopyOptions,
) !usize {
    std.debug.assert(st == .dir or st == .oci);
    std.debug.assert(sync_dir_limit == 4096);
    const arena = init.arena.allocator();
    const io = init.io;
    const parent = try Dir.cwd().openDir(io, source, .{ .iterate = true, .follow_symlinks = false });
    defer parent.close(io);
    const single_marker: Bytes = if (st == .dir) "manifest.json" else "oci-layout";
    if (parent.access(io, single_marker, .{})) |_| {
        if (st == .oci) return syncOciSingle(init, parent, source, dt, dest, opt);
        const name = std.fs.path.basename(mem.trimEnd(u8, source, "/"));
        const parts = mem.cutScalarLast(u8, name, ':');
        const repo_part = if (parts) |p| p[0] else name;
        const tag_part = if (parts) |p| p[1] else "latest";
        const s_ep = Endpoint{ .kind = .dir, .path = source };
        const d_ep = try syncDestEndpoint(arena, io, dt, dest, repo_part, tag_part);
        _ = try executeCopy(init, s_ep, d_ep, opt);
        return 1;
    } else |err| if (err != error.FileNotFound) return err;

    var queue: std.ArrayList(Bytes) = .empty;
    var root_it = parent.iterate();
    while (try root_it.next(io)) |item| {
        if (item.kind != .directory) continue;
        if (queue.items.len >= sync_dir_limit) return error.TooManyImages;
        try queue.append(arena, try arena.dupe(u8, item.name));
    }
    var count: usize = 0;
    var idx: usize = 0;
    while (idx < queue.items.len) : (idx += 1) {
        const rel = queue.items[idx];
        const sub = try parent.openDir(io, rel, .{ .iterate = true, .follow_symlinks = false });
        defer sub.close(io);
        if (sub.access(io, single_marker, .{})) |_| {
            const base = std.fs.path.basename(rel);
            const dir_prefix = std.fs.path.dirname(rel);
            const digest_split = mem.cutScalar(u8, base, '@');
            const colon_split = if (digest_split == null) mem.cutScalarLast(u8, base, ':') else null;
            const base_repo = if (digest_split) |p| p[0] else if (colon_split) |p| p[0] else base;
            const selector = if (digest_split) |p| p[1] else if (colon_split) |p| p[1] else "latest";
            const repo_part = if (scoped and dir_prefix != null)
                try arena.print("{s}/{s}", .{ dir_prefix.?, base_repo })
            else
                base_repo;
            const item_path = try std.fs.path.join(arena, &.{ source, rel });
            if (st == .oci and colon_split == null and digest_split == null) {
                count += try syncOciSingle(init, sub, item_path, dt, dest, opt);
                continue;
            }
            const s_ep = Endpoint{ .kind = if (st == .dir) .dir else .oci, .path = item_path };
            const d_ep = try syncDestEndpoint(arena, io, dt, dest, repo_part, selector);
            _ = try executeCopy(init, s_ep, d_ep, opt);
            count += 1;
        } else |err| {
            if (err != error.FileNotFound) return err;
            var sub_it = sub.iterate();
            while (try sub_it.next(io)) |child| {
                if (child.kind != .directory) continue;
                if (queue.items.len >= sync_dir_limit) return error.TooManyImages;
                try queue.append(arena, try std.fs.path.join(arena, &.{ rel, child.name }));
            }
        }
    }
    return count;
}

fn syncDestEndpoint(arena: mem.Allocator, io: Io, dt: SyncType, dest: Bytes, repo_prefix: Bytes, selector: Bytes) !Endpoint {
    std.debug.assert(repo_prefix.len > 0);
    std.debug.assert(selector.len > 0);
    const is_digest = mem.startsWith(u8, selector, "sha256:");
    const sep: u8 = if (is_digest) '@' else ':';
    switch (dt) {
        .docker => {
            const clean = mem.trimEnd(u8, mem.cutPrefix(u8, dest, "docker://") orelse dest, "/");
            return .{ .kind = .docker, .path = try arena.print("{s}/{s}{c}{s}", .{ clean, repo_prefix, sep, selector }) };
        },
        .dir, .oci => {
            const target_path = try arena.print("{s}/{s}{c}{s}", .{ mem.trimEnd(u8, dest, "/"), repo_prefix, sep, selector });
            if (std.fs.path.dirname(target_path)) |d| try Dir.cwd().createDirPath(io, d);
            return .{ .kind = if (dt == .dir) .dir else .oci, .path = target_path, .tag = if (dt == .oci and !is_digest) selector else null };
        },
    }
}
