//! Multi-platform OCI Image Index and Docker Manifest List management
//! (`manifest create`, `add`, `remove`, `inspect` and `push`).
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

const oci_index_mime = "application/vnd.oci.image.index.v1+json";
const docker_list_mime = "application/vnd.docker.distribution.manifest.list.v2+json";
const oci_manifest_mime = "application/vnd.oci.image.manifest.v1+json";
const docker_manifest_mime = "application/vnd.docker.distribution.manifest.v2+json";
const max_entries: u32 = 128;

const IndexDoc = struct {
    schemaVersion: u8 = 2,
    mediaType: Bytes = oci_index_mime,
    manifests: []const image.Descriptor,
};

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len == 0) return error.Usage;
    const sub = args[0];
    const rest = args[1..];
    if (eq(sub, "create")) return create(init, rest);
    if (eq(sub, "add")) return add(init, rest);
    if (eq(sub, "remove") or eq(sub, "rm")) return removeEntry(init, rest);
    if (eq(sub, "inspect")) return inspectCmd(init, rest);
    if (eq(sub, "push")) return pushCmd(init, rest);
    return error.Usage;
}

fn openEdit(init: std.process.Init) !image.Store {
    var store = try image.Store.open(init, "local/manifest", .never);
    store.target = null;
    store.publish_reference = false;
    return store;
}

fn lookupLocalDigest(store: *image.Store, name: Bytes) !Bytes {
    if (mem.startsWith(u8, name, "sha256:")) {
        try Content.validate(name);
        return name;
    }
    const ref = try registry.Reference.parse(store.arena, name);
    if (mem.startsWith(u8, ref.selector, "sha256:")) return ref.selector;
    const canonical = try ref.canonical(store.arena);
    const key = Content.hash(canonical);
    return store.dir.readFileAlloc(store.io, try store.arena.print("refs/{s}", .{key[7..]}), store.arena, .limited(72)) catch |err| switch (err) {
        error.FileNotFound => error.ImageNotCached,
        else => return err,
    };
}

fn saveIndex(store: *image.Store, ref: registry.Reference, entries: []const image.Descriptor, schema: image.Schema) !Bytes {
    std.debug.assert(entries.len <= max_entries);
    const mime: Bytes = if (schema == .oci) oci_index_mime else docker_list_mime;
    const doc = IndexDoc{ .mediaType = mime, .manifests = entries };
    const raw = try std.json.Stringify.valueAlloc(store.arena, doc, .{ .emit_null_optional_fields = false });
    const desc = try store.put(mime, raw);
    try store.tag(ref, desc.digest);
    return desc.digest;
}

fn memberDescriptor(store: *image.Store, digest: Bytes, override_plat: ?image.Platform) !image.Descriptor {
    var reader = store.*;
    reader.target = null;
    const img = try reader.inspect(digest);
    const raw = try reader.metadata(.manifests, img.manifest_digest, null);
    const doc = try reader.document(raw);
    return .{
        .mediaType = doc.mediaType orelse oci_manifest_mime,
        .digest = img.manifest_digest,
        .size = raw.len,
        .platform = override_plat orelse img.platform,
    };
}

fn appendMember(arena: mem.Allocator, list: *std.ArrayList(image.Descriptor), entry: image.Descriptor) !void {
    for (list.items) |*existing| {
        if (eq(existing.digest, entry.digest)) {
            existing.* = entry;
            return;
        }
        if (existing.platform) |ep| if (entry.platform) |np| {
            if (eq(ep.os, np.os) and eq(ep.architecture, np.architecture) and eq(ep.variant orelse "", np.variant orelse "")) {
                existing.* = entry;
                return;
            }
        };
    }
    if (list.items.len >= max_entries) return error.TooManyManifests;
    try list.append(arena, entry);
}

fn addSource(store: *image.Store, list: *std.ArrayList(image.Descriptor), source_name: Bytes, override_plat: ?image.Platform) !void {
    const digest = try lookupLocalDigest(store, source_name);
    const raw = try store.metadata(.manifests, digest, null);
    const doc = try store.document(raw);
    if (doc.manifests) |members| {
        if (override_plat) |plat| {
            const selected = try image.Document.select(members, plat);
            try appendMember(store.arena, list, try memberDescriptor(store, selected.digest, plat));
        } else {
            for (members) |m| try appendMember(store.arena, list, try memberDescriptor(store, m.digest, m.platform));
        }
        return;
    }
    try appendMember(store.arena, list, try memberDescriptor(store, digest, override_plat));
}

fn create(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len < 1) return error.Usage;
    const arena = init.arena.allocator();
    const list_ref = try registry.Reference.parse(arena, args[0]);
    if (mem.startsWith(u8, list_ref.selector, "sha256:")) return error.TagRequired;
    var store = try openEdit(init);
    defer store.close();
    var entries: std.ArrayList(image.Descriptor) = .empty;
    for (args[1..]) |member| try addSource(&store, &entries, member, null);
    const digest = try saveIndex(&store, list_ref, entries.items, .oci);
    return files.stdout(init, "{s}\n", .{digest});
}

fn add(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    var os_name: ?Bytes = null;
    var arch_name: ?Bytes = null;
    var variant: ?Bytes = null;
    var positional: std.ArrayList(Bytes) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--os")) |v| {
            if (!eq(v, "linux")) return error.InvalidPlatform;
            os_name = v;
        } else if (try Options.value(args, &i, "--arch")) |v| {
            const parsed = try image.Platform.parse(try arena.print("linux/{s}", .{v}));
            arch_name = parsed.architecture;
        } else if (try Options.value(args, &i, "--variant")) |v| {
            variant = v;
        } else if (!mem.startsWith(u8, args[i], "-")) {
            try positional.append(arena, args[i]);
        } else return error.Usage;
    }
    if (positional.items.len != 2) return error.Usage;
    const list_ref = try registry.Reference.parse(arena, positional.items[0]);
    if (mem.startsWith(u8, list_ref.selector, "sha256:")) return error.TagRequired;

    var store = try openEdit(init);
    defer store.close();
    const current_digest = try lookupLocalDigest(&store, positional.items[0]);
    const current_doc = try store.document(try store.metadata(.manifests, current_digest, null));
    const existing = current_doc.manifests orelse return error.NotAManifestList;
    var entries: std.ArrayList(image.Descriptor) = .empty;
    try entries.appendSlice(arena, existing);
    const override_plat: ?image.Platform = if (os_name != null or arch_name != null or variant != null)
        .{ .os = os_name orelse "linux", .architecture = arch_name orelse image.arch, .variant = variant }
    else
        null;
    try addSource(&store, &entries, positional.items[1], override_plat);
    const schema: image.Schema = if (eq(current_doc.mediaType orelse oci_index_mime, docker_list_mime)) .docker else .oci;
    const digest = try saveIndex(&store, list_ref, entries.items, schema);
    return files.stdout(init, "{s}\n", .{digest});
}

fn removeEntry(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len != 2) return error.Usage;
    const arena = init.arena.allocator();
    const list_ref = try registry.Reference.parse(arena, args[0]);
    if (mem.startsWith(u8, list_ref.selector, "sha256:")) return error.TagRequired;
    try Content.validate(args[1]);
    var store = try openEdit(init);
    defer store.close();
    const current_digest = try lookupLocalDigest(&store, args[0]);
    const current_doc = try store.document(try store.metadata(.manifests, current_digest, null));
    const existing = current_doc.manifests orelse return error.NotAManifestList;
    var kept: std.ArrayList(image.Descriptor) = .empty;
    var removed = false;
    for (existing) |m| {
        if (eq(m.digest, args[1])) {
            removed = true;
            continue;
        }
        try kept.append(arena, m);
    }
    if (!removed) return error.ManifestEntryNotFound;
    const schema: image.Schema = if (eq(current_doc.mediaType orelse oci_index_mime, docker_list_mime)) .docker else .oci;
    const digest = try saveIndex(&store, list_ref, kept.items, schema);
    return files.stdout(init, "{s}\n", .{digest});
}

fn inspectCmd(init: std.process.Init, args: []const Bytes) !u8 {
    var force_remote = false;
    var target: ?Bytes = null;
    for (args) |a| {
        if (eq(a, "--json")) continue;
        if (eq(a, "--remote")) {
            force_remote = true;
            continue;
        }
        if (!mem.startsWith(u8, a, "-") and target == null) target = a else return error.Usage;
    }
    var name = target orelse return error.Usage;
    if (mem.cutPrefix(u8, name, "docker://")) |stripped| {
        name = stripped;
        force_remote = true;
    }
    var store = try openEdit(init);
    defer store.close();
    if (!force_remote) {
        if (lookupLocalDigest(&store, name)) |digest| {
            const raw = try store.metadata(.manifests, digest, null);
            _ = try store.document(raw);
            return files.stdout(init, "{s}\n", .{mem.trimEnd(u8, raw, "\r\n")});
        } else |err| if (err != error.ImageNotCached) return err;
    }

    // Fetch remote manifest or index without downloading layers or caching.
    const arena = init.arena.allocator();
    const ref = try registry.Reference.parse(arena, name);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    const remote = try client.get(.manifests, ref.selector, null, image.max_json);
    const rdoc = try store.document(remote.data);
    try image.verifyMediaType(remote.content_type, rdoc.mediaType);
    return files.stdout(init, "{s}\n", .{mem.trimEnd(u8, remote.data, "\r\n")});
}

pub const Converted = struct {
    img: image.Image,
    raw: Bytes,
    mime: Bytes,
};

fn readCurrent(store: *image.Store, digest: Bytes) !Converted {
    var reader = store.*;
    reader.target = null;
    const img = try reader.inspect(digest);
    const raw = try reader.metadata(.manifests, img.manifest_digest, null);
    const doc = try reader.document(raw);
    return .{ .img = img, .raw = raw, .mime = doc.mediaType orelse oci_manifest_mime };
}

pub fn convertManifest(store: *image.Store, digest: Bytes, schema: image.Schema) !Converted {
    const cur = try readCurrent(store, digest);
    const want_mime: Bytes = if (schema == .oci) oci_manifest_mime else docker_manifest_mime;
    if (eq(cur.mime, want_mime)) {
        for (cur.img.layers) |l| {
            if (!eq(l.mediaType, try l.layerMime(schema))) break;
        } else return cur;
    }
    const converted = try store.assembleFormat(cur.img.config, cur.img.layers, schema);
    const new_raw = try store.metadata(.manifests, converted.manifest_digest, null);
    return .{ .img = converted, .raw = new_raw, .mime = want_mime };
}

fn pushCmd(init: std.process.Init, args: []const Bytes) !u8 {
    var format: ?image.Schema = null;
    var json = false;
    var list_name: ?Bytes = null;
    var dest_name: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--format")) |v| {
            format = std.meta.stringToEnum(image.Schema, v) orelse return error.InvalidImageFormat;
        } else if (eq(args[i], "--json")) {
            json = true;
        } else if (!mem.startsWith(u8, args[i], "-") and list_name == null) {
            list_name = args[i];
        } else if (!mem.startsWith(u8, args[i], "-") and dest_name == null) {
            dest_name = args[i];
        } else return error.Usage;
    }
    const src = list_name orelse return error.Usage;
    const dst = mem.cutPrefix(u8, dest_name orelse src, "docker://") orelse (dest_name orelse src);
    const dest_ref = try registry.Reference.parse(init.arena.allocator(), dst);
    if (mem.startsWith(u8, dest_ref.selector, "sha256:")) return error.TagRequired;

    var store = try openEdit(init);
    defer store.close();
    const top_digest = try lookupLocalDigest(&store, src);
    return pushAny(init, &store, top_digest, dest_ref, format, json);
}

fn hasFilterToken(hdr: ?Bytes, target: Bytes) bool {
    const raw = hdr orelse return false;
    var it = mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(mem.trim(u8, part, " \t"), target)) return true;
    }
    return false;
}

/// Uploads a manifest and verifies OCI-Subject. When pushing a manifest with
/// `subject` to a registry without Referrers API support (no OCI-Subject header),
/// falls back to the OCI Distribution v1.1 Referrers Tag Schema.
pub fn putManifestChecked(
    client: *registry.Client,
    base: Bytes,
    selector: Bytes,
    raw: Bytes,
    mime: Bytes,
    expected_digest: Bytes,
) !void {
    const arena = client.arena;
    const uri = try std.Uri.parse(try arena.print("{s}/manifests/{s}", .{ base, selector }));
    const reply = try client.request(.PUT, uri, .{ .data = raw }, mime, false);
    if (reply.status != .created) return error.RegistryManifestUploadFailed;
    if (reply.digest) |d| if (!eq(expected_digest, d)) return error.DigestMismatch;

    const doc = std.json.parseFromSliceLeaky(image.Document, arena, raw, .{ .ignore_unknown_fields = true }) catch return;
    const subj = doc.subject orelse return;
    try Content.validate(subj.digest);
    if (reply.oci_subject) |hdr| {
        if (!eq(mem.trim(u8, hdr, " \t"), subj.digest)) return error.InvalidSubjectHeader;
        return;
    }

    const ref_tag = try registry.referrersTag(arena, subj.digest);
    var updated: std.ArrayList(image.Descriptor) = .empty;
    if (client.get(.manifests, ref_tag, null, image.max_json)) |prev| {
        if (prev.content_type) |ct| {
            if (!std.ascii.eqlIgnoreCase(ct, oci_index_mime)) return error.InvalidReferrersIndex;
        }
        const idx_doc = std.json.parseFromSliceLeaky(image.Document, arena, prev.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidReferrersIndex;
        if (!eq(idx_doc.mediaType orelse "", oci_index_mime)) return error.InvalidReferrersIndex;
        const existing = idx_doc.manifests orelse return error.InvalidReferrersIndex;
        for (existing) |e| {
            if (eq(e.digest, expected_digest)) continue;
            try updated.append(arena, e);
        }
    } else |err| switch (err) {
        error.RegistryObjectNotFound => {},
        else => return err,
    }
    const art_type: ?Bytes = if (doc.artifactType) |at| (if (at.len > 0) at else if (doc.config) |c| c.mediaType else null) else if (doc.config) |c| c.mediaType else null;
    try updated.append(arena, .{
        .mediaType = mime,
        .digest = expected_digest,
        .size = raw.len,
        .artifactType = art_type,
        .annotations = doc.annotations,
    });
    const idx_payload = try std.json.Stringify.valueAlloc(arena, IndexDoc{ .mediaType = oci_index_mime, .manifests = updated.items }, .{ .emit_null_optional_fields = false });
    const put_uri = try std.Uri.parse(try arena.print("{s}/manifests/{s}", .{ base, ref_tag }));
    const put_idx = try client.request(.PUT, put_uri, .{ .data = idx_payload }, oci_index_mime, false);
    if (put_idx.status != .created) return error.RegistryManifestUploadFailed;
}

/// Lists referrers for `subject_digest` via `/v2/<name>/referrers/<digest>`,
/// falling back to the Referrers Tag Schema when the registry returns 404.
pub fn listReferrers(client: *registry.Client, subject_digest: Bytes, artifact_type: ?Bytes) ![]const image.Descriptor {
    const arena = client.arena;
    try Content.validate(subject_digest);
    const origin = try client.cfg.url(arena);
    var next_path: ?Bytes = if (artifact_type) |at| blk: {
        const comp = std.Uri.Component{ .raw = at };
        break :blk try arena.print("/v2/{s}/referrers/{s}?artifactType={f}", .{
            client.ref.repository, subject_digest, std.fmt.alt(comp, .formatEscaped),
        });
    } else try arena.print("/v2/{s}/referrers/{s}", .{ client.ref.repository, subject_digest });

    var all: std.ArrayList(image.Descriptor) = .empty;
    var pages: u32 = 0;
    var server_filtered = false;
    var used_fallback = false;
    while (next_path) |rel| : (pages += 1) {
        if (pages >= 128) return error.TooManyReferrerPages;
        const url = if (mem.startsWith(u8, rel, "http://") or mem.startsWith(u8, rel, "https://"))
            rel
        else if (mem.startsWith(u8, rel, "/"))
            try arena.print("{s}{s}", .{ origin, rel })
        else
            return error.RegistryOriginMismatch;
        const page = (try client.getJsonPage(url, image.max_json)) orelse {
            if (pages == 0) {
                used_fallback = true;
                break;
            }
            return error.RegistryObjectNotFound;
        };
        if (page.content_type) |ct| {
            if (!std.ascii.eqlIgnoreCase(ct, oci_index_mime)) return error.InvalidReferrersIndex;
        }
        if (hasFilterToken(page.oci_filters_applied, "artifactType")) server_filtered = true;
        const idx_doc = std.json.parseFromSliceLeaky(image.Document, arena, page.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidReferrersIndex;
        const items = idx_doc.manifests orelse return error.InvalidReferrersIndex;
        for (items) |item| {
            if (all.items.len >= 4096) return error.TooManyReferrers;
            try all.append(arena, item);
        }
        next_path = page.next_link;
    }

    if (used_fallback) {
        const ref_tag = try registry.referrersTag(arena, subject_digest);
        const fb = client.get(.manifests, ref_tag, null, image.max_json) catch |err| switch (err) {
            error.RegistryObjectNotFound => return &.{},
            else => return err,
        };
        const idx_doc = std.json.parseFromSliceLeaky(image.Document, arena, fb.data, .{ .ignore_unknown_fields = true }) catch return &.{};
        if (!eq(idx_doc.mediaType orelse "", oci_index_mime)) return &.{};
        const items = idx_doc.manifests orelse return &.{};
        for (items) |item| {
            if (all.items.len >= 4096) return error.TooManyReferrers;
            try all.append(arena, item);
        }
    }

    if (artifact_type) |want| {
        if (!server_filtered or used_fallback) {
            var filtered: std.ArrayList(image.Descriptor) = .empty;
            for (all.items) |item| {
                if (eq(item.artifactType orelse "", want)) try filtered.append(arena, item);
            }
            return filtered.items;
        }
    }
    return all.items;
}

/// Removes a deleted manifest's descriptor from the Referrers Tag Schema index
/// when the registry does not implement `/v2/<name>/referrers/<digest>`.
pub fn removeReferrerFromTagFallback(client: *registry.Client, base: Bytes, subject_digest: Bytes, deleted_digest: Bytes) !void {
    const arena = client.arena;
    try Content.validate(subject_digest);
    const probe_uri = try std.Uri.parse(try arena.print("{s}/referrers/{s}", .{ base, subject_digest }));
    const probe = try client.request(.GET, probe_uri, null, "", false);
    if (probe.status != .not_found) return;
    const ref_tag = try registry.referrersTag(arena, subject_digest);
    const fb = client.get(.manifests, ref_tag, null, image.max_json) catch |err| switch (err) {
        error.RegistryObjectNotFound => return,
        else => return err,
    };
    const idx_doc = std.json.parseFromSliceLeaky(image.Document, arena, fb.data, .{ .ignore_unknown_fields = true }) catch return;
    const existing = idx_doc.manifests orelse return;
    var kept: std.ArrayList(image.Descriptor) = .empty;
    var removed = false;
    for (existing) |e| {
        if (eq(e.digest, deleted_digest)) {
            removed = true;
            continue;
        }
        try kept.append(arena, e);
    }
    if (!removed) return;
    const payload = try std.json.Stringify.valueAlloc(arena, IndexDoc{ .mediaType = oci_index_mime, .manifests = kept.items }, .{ .emit_null_optional_fields = false });
    const put_uri = try std.Uri.parse(try arena.print("{s}/manifests/{s}", .{ base, ref_tag }));
    _ = try client.request(.PUT, put_uri, .{ .data = payload }, oci_index_mime, false);
}

fn uploadManifestObjects(store: *image.Store, base: Bytes, item: Converted, selector: Bytes) !usize {
    const mdoc = try store.document(item.raw);
    var uploaded: usize = @intFromBool(try @import("distribution.zig").uploadBlob(store, base, mdoc.config.?));
    for (item.img.layers) |layer_desc| {
        uploaded += @intFromBool(try @import("distribution.zig").uploadBlob(store, base, layer_desc));
    }
    try putManifestChecked(&store.client.?, base, selector, item.raw, item.mime, item.img.manifest_digest);
    return uploaded;
}

pub fn pushAny(init: std.process.Init, store: *image.Store, top_digest: Bytes, dest_ref: registry.Reference, format: ?image.Schema, json: bool) !u8 {
    const arena = store.arena;
    const cfg = try @import("auth.zig").config(init, dest_ref.host);
    store.client = registry.Client.init(init, dest_ref, cfg);
    const base = try arena.print("{s}/v2/{s}", .{ try cfg.url(arena), dest_ref.repository });
    const top_raw = try store.metadata(.manifests, top_digest, null);
    const top_doc = try store.document(top_raw);
    var uploaded: usize = 0;
    var total_blobs: usize = 0;

    if (top_doc.manifests) |entries| {
        const schema: image.Schema = format orelse if (eq(top_doc.mediaType orelse oci_index_mime, docker_list_mime)) .docker else .oci;
        var out_entries = try arena.alloc(image.Descriptor, entries.len);
        for (entries, 0..) |entry, idx| {
            const member = if (format != null) try convertManifest(store, entry.digest, schema) else try readCurrent(store, entry.digest);
            total_blobs += member.img.layers.len + 1;
            uploaded += try uploadManifestObjects(store, base, member, member.img.manifest_digest);
            out_entries[idx] = .{
                .mediaType = member.mime,
                .digest = member.img.manifest_digest,
                .size = member.raw.len,
                .platform = entry.platform orelse member.img.platform,
            };
        }
        const index_mime: Bytes = if (schema == .oci) oci_index_mime else docker_list_mime;
        const index_payload = if (format == null and eq(top_doc.mediaType orelse oci_index_mime, index_mime))
            top_raw
        else
            try std.json.Stringify.valueAlloc(arena, IndexDoc{ .mediaType = index_mime, .manifests = out_entries }, .{ .emit_null_optional_fields = false });
        const expected_digest = Content.hash(index_payload);
        try putManifestChecked(&store.client.?, base, dest_ref.selector, index_payload, index_mime, &expected_digest);
        const reused = total_blobs - uploaded;
        if (json) return files.json(init, .{ .digest = &expected_digest, .uploaded = uploaded, .reused = reused });
        return files.stdout(init, "{s} uploaded={d} reused={d}\n", .{ &expected_digest, uploaded, reused });
    }

    const single = if (format) |schema| try convertManifest(store, top_digest, schema) else try readCurrent(store, top_digest);
    uploaded = try uploadManifestObjects(store, base, single, dest_ref.selector);
    const reused = single.img.layers.len + 1 - uploaded;
    if (json) return files.json(init, .{ .digest = single.img.manifest_digest, .uploaded = uploaded, .reused = reused });
    return files.stdout(init, "{s} uploaded={d} reused={d}\n", .{ single.img.manifest_digest, uploaded, reused });
}
