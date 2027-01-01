//! Cosign/Skopeo-compatible ECDSA P-256 sigstore signature attachments
//! (`sha256-<hex>.sig`) and `containers-policy.json` trust evaluation.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Bytes = []const u8;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const files = @import("files.zig");
const Content = @import("content.zig");
const image = @import("image.zig");
const registry = @import("registry.zig");
const Options = @import("options.zig");
const eq = Options.eq;

const max_index_entries: usize = 256;
const max_sig_layers: usize = 64;

pub fn publicHost(host: Bytes) Bytes {
    return if (eq(host, "registry-1.docker.io")) "docker.io" else host;
}

const spki_p256_prefix = [_]u8{
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
};
const simplesigning_mime = "application/vnd.dev.cosign.simplesigning.v1+json";
const oci_manifest_mime = "application/vnd.oci.image.manifest.v1+json";
const oci_config_mime = "application/vnd.oci.image.config.v1+json";
const priv_header = "-----BEGIN ZCTR ECDSA P256 PRIVATE KEY-----";
const priv_footer = "-----END ZCTR ECDSA P256 PRIVATE KEY-----";
const pub_header = "-----BEGIN PUBLIC KEY-----";
const pub_footer = "-----END PUBLIC KEY-----";

pub const SignedIdentity = struct {
    type: Bytes = "matchRepoDigestOrExact",
    dockerReference: ?Bytes = null,
    dockerRepository: ?Bytes = null,
};

pub const FulcioPolicy = struct {
    caPath: ?Bytes = null,
    caData: ?Bytes = null,
    oidcIssuer: Bytes,
    subjectEmail: ?Bytes = null,
    subjectURI: ?Bytes = null,
    subjectURIPrefix: ?Bytes = null,
};

pub const Rule = struct {
    type: Bytes,
    keyPath: ?Bytes = null,
    keyData: ?Bytes = null,
    keyType: ?Bytes = null,
    gpgIdentity: ?Bytes = null,
    fulcio: ?FulcioPolicy = null,
    signedIdentity: ?SignedIdentity = null,
};

const PolicyFile = struct {
    default: []const Rule,
    transports: ?std.json.Value = null,
};

fn decodePemBody(arena: mem.Allocator, pem: Bytes, header: Bytes, footer: Bytes) ![]u8 {
    const trimmed = mem.trim(u8, pem, " \t\r\n");
    const after_hdr = mem.cutPrefix(u8, trimmed, header) orelse return error.InvalidKeyFormat;
    const body_raw = mem.cutSuffix(u8, mem.trim(u8, after_hdr, " \t\r\n"), footer) orelse return error.InvalidKeyFormat;
    var clean: std.ArrayList(u8) = .empty;
    for (body_raw) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        try clean.append(arena, c);
    }
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(clean.items) catch return error.InvalidKeyFormat;
    const out = try arena.alloc(u8, n);
    dec.decode(out, clean.items) catch return error.InvalidKeyFormat;
    return out;
}

pub fn parsePublicKey(arena: mem.Allocator, pem: Bytes) !Ecdsa.PublicKey {
    const der = try decodePemBody(arena, pem, pub_header, pub_footer);
    if (der.len != spki_p256_prefix.len + Ecdsa.PublicKey.uncompressed_sec1_encoded_length) return error.InvalidPublicKey;
    if (!mem.eql(u8, der[0..spki_p256_prefix.len], &spki_p256_prefix)) return error.InvalidPublicKey;
    return Ecdsa.PublicKey.fromSec1(der[spki_p256_prefix.len..]) catch error.InvalidPublicKey;
}

pub fn parsePrivateKey(arena: mem.Allocator, pem: Bytes) !Ecdsa.KeyPair {
    const raw = try decodePemBody(arena, pem, priv_header, priv_footer);
    defer std.crypto.secureZero(u8, raw);
    if (raw.len != Ecdsa.SecretKey.encoded_length) return error.InvalidPrivateKey;
    var scalar: [Ecdsa.SecretKey.encoded_length]u8 = undefined;
    @memcpy(&scalar, raw);
    defer std.crypto.secureZero(u8, &scalar);
    const sk = Ecdsa.SecretKey.fromBytes(scalar) catch return error.InvalidPrivateKey;
    return Ecdsa.KeyPair.fromSecretKey(sk) catch error.InvalidPrivateKey;
}

pub fn formatPublicKeyPem(arena: mem.Allocator, pub_key: Ecdsa.PublicKey) !Bytes {
    var spki: [spki_p256_prefix.len + Ecdsa.PublicKey.uncompressed_sec1_encoded_length]u8 = undefined;
    @memcpy(spki[0..spki_p256_prefix.len], &spki_p256_prefix);
    const sec1 = pub_key.toUncompressedSec1();
    @memcpy(spki[spki_p256_prefix.len..], &sec1);
    const enc = std.base64.standard.Encoder;
    const b64 = try arena.alloc(u8, enc.calcSize(spki.len));
    _ = enc.encode(b64, &spki);
    if (b64.len > 64) {
        return arena.print("{s}\n{s}\n{s}\n{s}\n", .{ pub_header, b64[0..64], b64[64..], pub_footer });
    }
    return arena.print("{s}\n{s}\n{s}\n", .{ pub_header, b64, pub_footer });
}

pub fn keygen(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var prefix: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--output-prefix") orelse try Options.value(args, &i, "-o")) |v| {
            if (prefix != null or v.len == 0) return error.Usage;
            prefix = v;
        } else return error.Usage;
    }
    const base_out = prefix orelse return error.Usage;
    const pub_path = try arena.print("{s}.pub", .{base_out});
    const priv_path = try arena.print("{s}.key", .{base_out});

    const kp = Ecdsa.KeyPair.generate(io);
    const pub_pem = try formatPublicKeyPem(arena, kp.public_key);
    var sk_bytes = kp.secret_key.toBytes();
    defer std.crypto.secureZero(u8, &sk_bytes);
    const enc = std.base64.standard.Encoder;
    var b64_buf: [64]u8 = undefined;
    const priv_b64 = enc.encode(&b64_buf, &sk_bytes);
    defer std.crypto.secureZero(u8, &b64_buf);
    const priv_pem = try arena.print("{s}\n{s}\n{s}\n", .{ priv_header, priv_b64, priv_footer });
    defer std.crypto.secureZero(u8, @constCast(priv_pem));

    const priv_base = std.fs.path.basename(priv_path);
    const priv_parent = try files.outputParent(init, priv_path, false);
    defer priv_parent.close(io);
    var priv_tmp = try priv_parent.createFileAtomic(io, priv_base, .{ .replace = false, .permissions = .fromMode(0o600) });
    defer priv_tmp.deinit(io);
    try priv_tmp.file.writeStreamingAll(io, priv_pem);
    try priv_tmp.link(io);
    errdefer priv_parent.deleteFile(io, priv_base) catch {};

    const pub_parent = try files.outputParent(init, pub_path, false);
    defer pub_parent.close(io);
    var pub_tmp = try pub_parent.createFileAtomic(io, std.fs.path.basename(pub_path), .{ .replace = false, .permissions = .fromMode(0o644) });
    defer pub_tmp.deinit(io);
    try pub_tmp.file.writeStreamingAll(io, pub_pem);
    try pub_tmp.link(io);
    return files.stdout(init, "{s}\n", .{pub_path});
}

pub fn signPayload(arena: mem.Allocator, io: Io, kp: Ecdsa.KeyPair, docker_ref: Bytes, manifest_digest: Bytes) !struct { payload: Bytes, signature_b64: Bytes } {
    try Content.validate(manifest_digest);
    const payload_obj = .{
        .critical = .{
            .identity = .{ .@"docker-reference" = docker_ref },
            .image = .{ .@"docker-manifest-digest" = manifest_digest },
            .type = "cosign container image signature",
        },
        .optional = .{ .creator = "zctr" },
    };
    const payload = try std.json.Stringify.valueAlloc(arena, payload_obj, .{});
    var noise: [Ecdsa.noise_length]u8 = undefined;
    try io.randomSecure(&noise);
    defer std.crypto.secureZero(u8, &noise);
    const sig = kp.sign(payload, noise) catch return error.SigningFailed;
    var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const der = sig.toDer(&der_buf);
    const enc = std.base64.standard.Encoder;
    const sig_b64 = try arena.alloc(u8, enc.calcSize(der.len));
    _ = enc.encode(sig_b64, der);
    return .{ .payload = payload, .signature_b64 = sig_b64 };
}

pub fn uploadBytes(client: *registry.Client, base: Bytes, data: Bytes) !struct { digest: Bytes, size: usize } {
    const arena = client.arena;
    const hash = Content.hash(data);
    const digest = try arena.dupe(u8, &hash);
    const head_uri = try std.Uri.parse(try arena.print("{s}/blobs/{s}", .{ base, digest }));
    const check = try client.request(.HEAD, head_uri, null, "", false);
    if (check.status == .ok) return .{ .digest = digest, .size = data.len };
    if (check.status != .not_found) return error.RegistryBlobCheckFailed;

    const post_uri = try std.Uri.parse(try arena.print("{s}/blobs/uploads/", .{base}));
    const post = try client.request(.POST, post_uri, .{ .data = "" }, "", false);
    if (post.status != .accepted) return error.RegistryUploadRejected;
    const loc = post.location orelse return error.MissingUploadLocation;
    if (mem.findScalar(u8, loc, '#') != null) return error.InvalidUploadLocation;
    var loc_buf = try arena.alloc(u8, loc.len + 4096);
    @memcpy(loc_buf[0..loc.len], loc);
    var active_uri: ?std.Uri = try post_uri.resolveInPlace(loc.len, &loc_buf);
    errdefer if (active_uri) |u| client.cancelUpload(u);
    const raw_loc = try arena.print("{f}", .{active_uri.?});
    const target = try arena.print("{s}{c}digest={s}", .{ raw_loc, if (mem.findScalar(u8, raw_loc, '?') != null) @as(u8, '&') else '?', digest });
    var buf = try arena.alloc(u8, target.len + 4096);
    @memcpy(buf[0..target.len], target);
    const put_uri = try active_uri.?.resolveInPlace(target.len, &buf);
    const put = try client.requestOpts(.PUT, put_uri, .{ .data = data }, "application/octet-stream", false, .{ .allow_foreign_host = true });
    if (put.status != .created) return error.RegistryBlobUploadFailed;
    if (put.digest) |d| if (!eq(d, digest)) return error.DigestMismatch;
    active_uri = null;
    return .{ .digest = digest, .size = data.len };
}

const SigLayer = struct {
    mediaType: Bytes,
    digest: Bytes,
    size: usize,
    annotations: ?struct {
        @"dev.cosignproject.cosign/signature": ?Bytes = null,
        @"dev.sigstore.cosign/certificate": ?Bytes = null,
        @"dev.sigstore.cosign/chain": ?Bytes = null,
    } = null,
};

fn buildSimpleSigningPayload(arena: mem.Allocator, docker_ref: Bytes, manifest_digest: Bytes) !Bytes {
    try Content.validate(manifest_digest);
    const payload_obj = .{
        .critical = .{
            .identity = .{ .@"docker-reference" = docker_ref },
            .image = .{ .@"docker-manifest-digest" = manifest_digest },
            .type = "cosign container image signature",
        },
        .optional = .{ .creator = "zctr" },
    };
    return std.json.Stringify.valueAlloc(arena, payload_obj, .{});
}

fn appendAttachmentLayer(client: *registry.Client, manifest_digest: Bytes, payload: Bytes, sig_value: Bytes, cert_pem: ?Bytes, chain_pem: ?Bytes) !Bytes {
    const arena = client.arena;
    const base = try arena.print("{s}/v2/{s}", .{ try client.cfg.url(arena), client.ref.repository });
    const sig_tag = try arena.print("sha256-{s}.sig", .{manifest_digest[7..]});

    var layers: std.ArrayList(SigLayer) = .empty;
    var diff_ids: std.ArrayList(Bytes) = .empty;
    if (client.get(.manifests, sig_tag, null, 256 * 1024)) |prev_att| {
        const PrevDoc = struct { layers: ?[]const SigLayer = null };
        if (std.json.parseFromSliceLeaky(PrevDoc, arena, prev_att.data, .{ .ignore_unknown_fields = true })) |prev| {
            if (prev.layers) |existing| {
                if (existing.len >= max_sig_layers) return error.TooManySignatures;
                for (existing) |item| {
                    Content.validate(item.digest) catch continue;
                    try layers.append(arena, item);
                    try diff_ids.append(arena, item.digest);
                }
            }
        } else |_| {}
    } else |err| switch (err) {
        error.RegistryObjectNotFound => {},
        else => return err,
    }

    const layer_blob = try uploadBytes(client, base, payload);
    try layers.append(arena, .{
        .mediaType = simplesigning_mime,
        .digest = layer_blob.digest,
        .size = layer_blob.size,
        .annotations = .{
            .@"dev.cosignproject.cosign/signature" = sig_value,
            .@"dev.sigstore.cosign/certificate" = cert_pem,
            .@"dev.sigstore.cosign/chain" = chain_pem,
        },
    });
    try diff_ids.append(arena, layer_blob.digest);

    const cfg_obj = .{
        .architecture = "",
        .os = "",
        .rootfs = .{ .type = "layers", .diff_ids = diff_ids.items },
    };
    const cfg_bytes = try std.json.Stringify.valueAlloc(arena, cfg_obj, .{});
    const cfg_blob = try uploadBytes(client, base, cfg_bytes);
    const att_manifest = .{
        .schemaVersion = @as(u8, 2),
        .mediaType = oci_manifest_mime,
        .config = .{ .mediaType = oci_config_mime, .digest = cfg_blob.digest, .size = cfg_blob.size },
        .layers = layers.items,
    };
    const att_raw = try std.json.Stringify.valueAlloc(arena, att_manifest, .{ .emit_null_optional_fields = false });
    const att_digest = Content.hash(att_raw);
    const uri = try std.Uri.parse(try arena.print("{s}/manifests/{s}", .{ base, sig_tag }));
    const reply = try client.request(.PUT, uri, .{ .data = att_raw }, oci_manifest_mime, false);
    if (reply.status != .created) return error.RegistryManifestUploadFailed;
    if (reply.digest) |d| if (!eq(&att_digest, d)) return error.DigestMismatch;
    return arena.dupe(u8, &att_digest);
}

fn publishSingleAttachment(client: *registry.Client, kp: Ecdsa.KeyPair, docker_ref: Bytes, manifest_digest: Bytes) !Bytes {
    std.debug.assert(docker_ref.len > 0);
    const signed = try signPayload(client.arena, client.process.io, kp, docker_ref, manifest_digest);
    return appendAttachmentLayer(client, manifest_digest, signed.payload, signed.signature_b64, null, null);
}

fn publishSingleKeyless(
    init: std.process.Init,
    client: *registry.Client,
    kp: Ecdsa.KeyPair,
    leaf_pem: Bytes,
    chain_pem: Bytes,
    docker_ref: Bytes,
    manifest_digest: Bytes,
) !Bytes {
    const signed = try signPayload(client.arena, init.io, kp, docker_ref, manifest_digest);
    return appendAttachmentLayer(client, manifest_digest, signed.payload, signed.signature_b64, leaf_pem, if (chain_pem.len > 0) chain_pem else null);
}

pub fn publishKeylessAttachment(
    init: std.process.Init,
    client: *registry.Client,
    fulcio_url: Bytes,
    oidc_token: Bytes,
    docker_ref: Bytes,
    manifest_digest: Bytes,
) !Bytes {
    std.debug.assert(docker_ref.len > 0);
    try Content.validate(manifest_digest);
    const x509 = @import("trust_x509.zig");
    var kp = Ecdsa.KeyPair.generate(init.io);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&kp.secret_key));
    const cert_res = try x509.fetchFulcioCert(init, fulcio_url, oidc_token, kp);
    const fetched = try client.get(.manifests, manifest_digest, null, image.max_json);
    if (!eq(&fetched.content.digest, manifest_digest)) return error.DigestMismatch;
    const doc = std.json.parseFromSliceLeaky(image.Document, client.arena, fetched.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidManifest;
    if (doc.manifests) |entries| {
        if (entries.len > max_index_entries) return error.TooManyManifests;
        for (entries) |entry| {
            _ = try publishSingleKeyless(init, client, kp, cert_res.leaf_pem, cert_res.chain_pem, docker_ref, entry.digest);
        }
    }
    return publishSingleKeyless(init, client, kp, cert_res.leaf_pem, cert_res.chain_pem, docker_ref, manifest_digest);
}

pub fn publishCertAttachment(
    init: std.process.Init,
    client: *registry.Client,
    kp: Ecdsa.KeyPair,
    cert_pem: Bytes,
    chain_pem: Bytes,
    docker_ref: Bytes,
    manifest_digest: Bytes,
) !Bytes {
    std.debug.assert(docker_ref.len > 0);
    try Content.validate(manifest_digest);
    const x509 = @import("trust_x509.zig");
    if ((try x509.parsePemCerts(client.arena, cert_pem)).len == 0) return error.InvalidCertificatePem;
    const fetched = try client.get(.manifests, manifest_digest, null, image.max_json);
    if (!eq(&fetched.content.digest, manifest_digest)) return error.DigestMismatch;
    const doc = std.json.parseFromSliceLeaky(image.Document, client.arena, fetched.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidManifest;
    if (doc.manifests) |entries| {
        if (entries.len > max_index_entries) return error.TooManyManifests;
        for (entries) |entry| {
            _ = try publishSingleKeyless(init, client, kp, cert_pem, chain_pem, docker_ref, entry.digest);
        }
    }
    return publishSingleKeyless(init, client, kp, cert_pem, chain_pem, docker_ref, manifest_digest);
}

fn publishSingleGpg(
    init: std.process.Init,
    client: *registry.Client,
    key_id: Bytes,
    homedir: ?Bytes,
    docker_ref: Bytes,
    manifest_digest: Bytes,
) !Bytes {
    const payload = try buildSimpleSigningPayload(client.arena, docker_ref, manifest_digest);
    const sig_asc = try @import("trust_gpg.zig").signDetached(init, key_id, homedir, payload);
    return appendAttachmentLayer(client, manifest_digest, payload, sig_asc, null, null);
}

pub fn publishGpgAttachment(
    init: std.process.Init,
    client: *registry.Client,
    key_id: Bytes,
    homedir: ?Bytes,
    docker_ref: Bytes,
    manifest_digest: Bytes,
) !Bytes {
    std.debug.assert(docker_ref.len > 0);
    try Content.validate(manifest_digest);
    const fetched = try client.get(.manifests, manifest_digest, null, image.max_json);
    if (!eq(&fetched.content.digest, manifest_digest)) return error.DigestMismatch;
    const doc = std.json.parseFromSliceLeaky(image.Document, client.arena, fetched.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidManifest;
    if (doc.manifests) |entries| {
        if (entries.len > max_index_entries) return error.TooManyManifests;
        for (entries) |entry| {
            _ = try publishSingleGpg(init, client, key_id, homedir, docker_ref, entry.digest);
        }
    }
    return publishSingleGpg(init, client, key_id, homedir, docker_ref, manifest_digest);
}

fn verifySingleFulcioAttachment(
    client: *registry.Client,
    ca_pem: Bytes,
    now_sec: i64,
    expected_digest: Bytes,
    cert_override: ?Bytes,
    chain_override: ?Bytes,
    want_identity: ?@import("trust_x509.zig").Identity,
    want_issuer: ?Bytes,
    identity: SignedIdentity,
    req_ref: registry.Reference,
) !void {
    const arena = client.arena;
    const x509 = @import("trust_x509.zig");
    try Content.validate(expected_digest);
    try validateIdentityPolicy(arena, identity);
    const sig_tag = try arena.print("sha256-{s}.sig", .{expected_digest[7..]});
    const raw_att = client.get(.manifests, sig_tag, null, 256 * 1024) catch |err| switch (err) {
        error.RegistryObjectNotFound => return error.SignatureRequired,
        else => return err,
    };
    const doc = std.json.parseFromSliceLeaky(SigManifest, arena, raw_att.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidImageSignature;
    if (doc.layers.len > max_sig_layers) return error.TooManySignatures;
    var last_err: anyerror = error.SignatureRequired;
    for (doc.layers) |l| {
        if (!eq(l.mediaType, simplesigning_mime) or l.size > 65536) continue;
        const ann = l.annotations orelse continue;
        const sig_b64 = ann.@"dev.cosignproject.cosign/signature" orelse continue;
        const leaf_pem = cert_override orelse ann.@"dev.sigstore.cosign/certificate" orelse {
            last_err = error.CertificateRequired;
            continue;
        };
        const chain_pem = chain_override orelse ann.@"dev.sigstore.cosign/chain" orelse "";
        const pub_key = x509.verifyChainAndClaims(arena, leaf_pem, chain_pem, ca_pem, now_sec, want_identity, want_issuer) catch |err| {
            last_err = err;
            continue;
        };
        Content.validate(l.digest) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        const blob = client.get(.blobs, l.digest, null, 65536) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        blob.content.check(l.digest, l.size) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        if (verifyPayloadBytes(arena, pub_key, blob.data, sig_b64, expected_digest, identity, req_ref)) |_| {
            return;
        } else |err| switch (err) {
            error.InvalidTrustPolicy, error.UnsupportedIdentityPolicy => return err,
            else => last_err = err,
        }
    }
    return last_err;
}

pub fn verifyFulcioAttachment(
    init: std.process.Init,
    client: *registry.Client,
    expected_digest: Bytes,
    cert_override: ?Bytes,
    chain_override: ?Bytes,
    ca_roots_path: ?Bytes,
    ca_pem_override: ?Bytes,
    want_identity: ?@import("trust_x509.zig").Identity,
    want_issuer: ?Bytes,
    identity: SignedIdentity,
    req_ref: registry.Reference,
) !void {
    return verifyFulcioAttachmentScoped(init, client, expected_digest, null, cert_override, chain_override, ca_roots_path, ca_pem_override, want_identity, want_issuer, identity, req_ref);
}

pub fn verifyFulcioAttachmentScoped(
    init: std.process.Init,
    client: *registry.Client,
    expected_digest: Bytes,
    selected_sub_digest: ?Bytes,
    cert_override: ?Bytes,
    chain_override: ?Bytes,
    ca_roots_path: ?Bytes,
    ca_pem_override: ?Bytes,
    want_identity: ?@import("trust_x509.zig").Identity,
    want_issuer: ?Bytes,
    identity: SignedIdentity,
    req_ref: registry.Reference,
) !void {
    const x509 = @import("trust_x509.zig");
    try Content.validate(expected_digest);
    const ca_pem = ca_pem_override orelse try x509.loadCaBundle(init, ca_roots_path);
    const now_sec: i64 = @intCast(@divTrunc(files.now(init.io), 1000));
    if (verifySingleFulcioAttachment(client, ca_pem, now_sec, expected_digest, cert_override, chain_override, want_identity, want_issuer, identity, req_ref)) |_| {
        return;
    } else |top_err| {
        switch (top_err) {
            error.SignatureRequired, error.InvalidImageSignature, error.SignatureIdentityMismatch => {},
            else => return top_err,
        }
        if (selected_sub_digest) |sub_digest| {
            try verifySingleFulcioAttachment(client, ca_pem, now_sec, sub_digest, cert_override, chain_override, want_identity, want_issuer, identity, req_ref);
            return;
        }
        const fetched = client.get(.manifests, expected_digest, null, image.max_json) catch return top_err;
        if (!eq(&fetched.content.digest, expected_digest)) return error.DigestMismatch;
        const doc = std.json.parseFromSliceLeaky(image.Document, client.arena, fetched.data, .{ .ignore_unknown_fields = true }) catch return top_err;
        const entries = doc.manifests orelse return top_err;
        if (entries.len == 0) return top_err;
        if (entries.len > max_index_entries) return error.TooManyManifests;
        for (entries) |entry| {
            try verifySingleFulcioAttachment(client, ca_pem, now_sec, entry.digest, cert_override, chain_override, want_identity, want_issuer, identity, req_ref);
        }
    }
}

fn verifySingleGpgAttachment(
    init: std.process.Init,
    client: *registry.Client,
    expected_digest: Bytes,
    keyring_path: ?Bytes,
    key_data: ?Bytes,
    expected_id: ?Bytes,
    identity: SignedIdentity,
    req_ref: registry.Reference,
) !void {
    const arena = client.arena;
    const gpg = @import("trust_gpg.zig");
    try Content.validate(expected_digest);
    try validateIdentityPolicy(arena, identity);
    const sig_tag = try arena.print("sha256-{s}.sig", .{expected_digest[7..]});
    const raw_att = client.get(.manifests, sig_tag, null, 256 * 1024) catch |err| switch (err) {
        error.RegistryObjectNotFound => return error.SignatureRequired,
        else => return err,
    };
    const doc = std.json.parseFromSliceLeaky(SigManifest, arena, raw_att.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidImageSignature;
    if (doc.layers.len > max_sig_layers) return error.TooManySignatures;
    var last_err: anyerror = error.SignatureRequired;
    for (doc.layers) |l| {
        if (!eq(l.mediaType, simplesigning_mime) or l.size > 65536) continue;
        const ann = l.annotations orelse continue;
        const sig_asc = ann.@"dev.cosignproject.cosign/signature" orelse continue;
        if (!mem.startsWith(u8, mem.trimStart(u8, sig_asc, " \t\r\n"), "-----BEGIN PGP SIGNATURE-----")) continue;
        Content.validate(l.digest) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        const blob = client.get(.blobs, l.digest, null, 65536) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        blob.content.check(l.digest, l.size) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        gpg.verifyDetached(init, keyring_path, key_data, expected_id, blob.data, sig_asc) catch |err| {
            last_err = err;
            continue;
        };
        const parsed = std.json.parseFromSliceLeaky(SimpleSigningDoc, arena, blob.data, .{ .ignore_unknown_fields = true }) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        if (!eq(parsed.critical.type, "cosign container image signature") and !eq(parsed.critical.type, "atomic container signature")) {
            last_err = error.InvalidImageSignature;
            continue;
        }
        if (!eq(parsed.critical.image.@"docker-manifest-digest", expected_digest)) {
            last_err = error.SignatureDigestMismatch;
            continue;
        }
        checkSignedIdentity(arena, parsed.critical.identity.@"docker-reference", identity, req_ref) catch |err| switch (err) {
            error.InvalidTrustPolicy, error.UnsupportedIdentityPolicy => return err,
            else => {
                last_err = err;
                continue;
            },
        };
        return;
    }
    return last_err;
}

pub fn verifyGpgAttachment(
    init: std.process.Init,
    client: *registry.Client,
    expected_digest: Bytes,
    keyring_path: ?Bytes,
    key_data: ?Bytes,
    expected_id: ?Bytes,
    identity: SignedIdentity,
    req_ref: registry.Reference,
) !void {
    return verifyGpgAttachmentScoped(init, client, expected_digest, null, keyring_path, key_data, expected_id, identity, req_ref);
}

pub fn verifyGpgAttachmentScoped(
    init: std.process.Init,
    client: *registry.Client,
    expected_digest: Bytes,
    selected_sub_digest: ?Bytes,
    keyring_path: ?Bytes,
    key_data: ?Bytes,
    expected_id: ?Bytes,
    identity: SignedIdentity,
    req_ref: registry.Reference,
) !void {
    try Content.validate(expected_digest);
    if (verifySingleGpgAttachment(init, client, expected_digest, keyring_path, key_data, expected_id, identity, req_ref)) |_| {
        return;
    } else |top_err| {
        switch (top_err) {
            error.SignatureRequired, error.InvalidImageSignature, error.SignatureIdentityMismatch => {},
            else => return top_err,
        }
        if (selected_sub_digest) |sub_digest| {
            try verifySingleGpgAttachment(init, client, sub_digest, keyring_path, key_data, expected_id, identity, req_ref);
            return;
        }
        const fetched = client.get(.manifests, expected_digest, null, image.max_json) catch return top_err;
        if (!eq(&fetched.content.digest, expected_digest)) return error.DigestMismatch;
        const doc = std.json.parseFromSliceLeaky(image.Document, client.arena, fetched.data, .{ .ignore_unknown_fields = true }) catch return top_err;
        const entries = doc.manifests orelse return top_err;
        if (entries.len == 0) return top_err;
        if (entries.len > max_index_entries) return error.TooManyManifests;
        for (entries) |entry| {
            try verifySingleGpgAttachment(init, client, entry.digest, keyring_path, key_data, expected_id, identity, req_ref);
        }
    }
}

pub fn publishAttachment(client: *registry.Client, kp: Ecdsa.KeyPair, docker_ref: Bytes, manifest_digest: Bytes) !Bytes {
    std.debug.assert(docker_ref.len > 0);
    try Content.validate(manifest_digest);
    const fetched = try client.get(.manifests, manifest_digest, null, image.max_json);
    if (!eq(&fetched.content.digest, manifest_digest)) return error.DigestMismatch;
    const doc = std.json.parseFromSliceLeaky(image.Document, client.arena, fetched.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidManifest;
    if (doc.manifests) |entries| {
        if (entries.len > max_index_entries) return error.TooManyManifests;
        for (entries) |entry| {
            _ = try publishSingleAttachment(client, kp, docker_ref, entry.digest);
        }
    }
    return publishSingleAttachment(client, kp, docker_ref, manifest_digest);
}

const SigManifest = struct {
    layers: []const SigLayer,
};

const SimpleSigningDoc = struct {
    critical: struct {
        identity: struct { @"docker-reference": Bytes },
        image: struct { @"docker-manifest-digest": Bytes },
        type: Bytes,
    },
};

pub fn verifyPayloadBytes(arena: mem.Allocator, pub_key: Ecdsa.PublicKey, payload: Bytes, sig_b64: Bytes, expected_digest: Bytes, identity: SignedIdentity, req_ref: registry.Reference) !void {
    const dec = std.base64.standard.Decoder;
    const der_len = dec.calcSizeForSlice(sig_b64) catch return error.InvalidImageSignature;
    if (der_len > Ecdsa.Signature.der_encoded_length_max) return error.InvalidImageSignature;
    const der = try arena.alloc(u8, der_len);
    dec.decode(der, sig_b64) catch return error.InvalidImageSignature;
    const sig = Ecdsa.Signature.fromDer(der) catch return error.InvalidImageSignature;
    sig.verify(payload, pub_key) catch return error.InvalidImageSignature;

    const parsed = std.json.parseFromSliceLeaky(SimpleSigningDoc, arena, payload, .{ .ignore_unknown_fields = true }) catch return error.InvalidImageSignature;
    if (!eq(parsed.critical.type, "cosign container image signature")) return error.InvalidImageSignature;
    if (!eq(parsed.critical.image.@"docker-manifest-digest", expected_digest)) return error.SignatureDigestMismatch;
    try checkSignedIdentity(arena, parsed.critical.identity.@"docker-reference", identity, req_ref);
}

fn validateIdentityPolicy(arena: mem.Allocator, identity: SignedIdentity) !void {
    if (eq(identity.type, "matchRepository") or eq(identity.type, "matchExact") or eq(identity.type, "matchRepoDigestOrExact")) {
        return;
    }
    if (eq(identity.type, "exactReference")) {
        _ = registry.Reference.parse(arena, identity.dockerReference orelse return error.InvalidTrustPolicy) catch return error.InvalidTrustPolicy;
        return;
    }
    if (eq(identity.type, "exactRepository")) {
        _ = registry.Reference.parse(arena, identity.dockerRepository orelse return error.InvalidTrustPolicy) catch return error.InvalidTrustPolicy;
        return;
    }
    return error.UnsupportedIdentityPolicy;
}

fn canonicalPublicRef(arena: mem.Allocator, r: registry.Reference) !Bytes {
    const sep: u8 = if (mem.startsWith(u8, r.selector, "sha256:")) '@' else ':';
    return arena.print("{s}/{s}{c}{s}", .{ publicHost(r.host), r.repository, sep, r.selector });
}

fn checkSignedIdentity(arena: mem.Allocator, claimed_raw: Bytes, identity: SignedIdentity, req_ref: registry.Reference) !void {
    try validateIdentityPolicy(arena, identity);
    const claimed = registry.Reference.parse(arena, claimed_raw) catch return error.SignatureIdentityMismatch;
    const claimed_repo = try arena.print("{s}/{s}", .{ publicHost(claimed.host), claimed.repository });
    const req_repo = try arena.print("{s}/{s}", .{ publicHost(req_ref.host), req_ref.repository });
    if (eq(identity.type, "matchRepository")) {
        if (!eq(claimed_repo, req_repo)) return error.SignatureIdentityMismatch;
    } else if (eq(identity.type, "matchExact")) {
        if (mem.startsWith(u8, req_ref.selector, "sha256:")) return error.SignatureIdentityMismatch;
        if (!eq(try canonicalPublicRef(arena, claimed), try canonicalPublicRef(arena, req_ref))) return error.SignatureIdentityMismatch;
    } else if (eq(identity.type, "matchRepoDigestOrExact")) {
        if (mem.startsWith(u8, req_ref.selector, "sha256:")) {
            if (!eq(claimed_repo, req_repo)) return error.SignatureIdentityMismatch;
        } else if (!eq(try canonicalPublicRef(arena, claimed), try canonicalPublicRef(arena, req_ref))) {
            return error.SignatureIdentityMismatch;
        }
    } else if (eq(identity.type, "exactReference")) {
        const want = registry.Reference.parse(arena, identity.dockerReference orelse return error.InvalidTrustPolicy) catch return error.InvalidTrustPolicy;
        if (!eq(try canonicalPublicRef(arena, claimed), try canonicalPublicRef(arena, want))) return error.SignatureIdentityMismatch;
    } else if (eq(identity.type, "exactRepository")) {
        const want_str = identity.dockerRepository orelse return error.InvalidTrustPolicy;
        const want = registry.Reference.parse(arena, want_str) catch return error.InvalidTrustPolicy;
        const want_repo = try arena.print("{s}/{s}", .{ publicHost(want.host), want.repository });
        if (!eq(claimed_repo, want_repo)) return error.SignatureIdentityMismatch;
    } else return error.UnsupportedIdentityPolicy;
}

fn verifySingleAttachment(client: *registry.Client, pub_key: Ecdsa.PublicKey, expected_digest: Bytes, identity: SignedIdentity, req_ref: registry.Reference) !void {
    const arena = client.arena;
    try Content.validate(expected_digest);
    try validateIdentityPolicy(arena, identity);
    const sig_tag = try arena.print("sha256-{s}.sig", .{expected_digest[7..]});
    const raw_att = client.get(.manifests, sig_tag, null, 256 * 1024) catch |err| switch (err) {
        error.RegistryObjectNotFound => return error.SignatureRequired,
        else => return err,
    };
    const doc = std.json.parseFromSliceLeaky(SigManifest, arena, raw_att.data, .{ .ignore_unknown_fields = true }) catch return error.InvalidImageSignature;
    if (doc.layers.len > max_sig_layers) return error.TooManySignatures;
    var last_err: anyerror = error.SignatureRequired;
    for (doc.layers) |l| {
        if (!eq(l.mediaType, simplesigning_mime) or l.size > 65536) continue;
        const sig_b64 = if (l.annotations) |a| a.@"dev.cosignproject.cosign/signature" orelse continue else continue;
        Content.validate(l.digest) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        const blob = client.get(.blobs, l.digest, null, 65536) catch |err| switch (err) {
            error.RegistryObjectNotFound, error.ContentTooLarge => {
                last_err = error.InvalidImageSignature;
                continue;
            },
            else => return err,
        };
        blob.content.check(l.digest, l.size) catch {
            last_err = error.InvalidImageSignature;
            continue;
        };
        if (verifyPayloadBytes(arena, pub_key, blob.data, sig_b64, expected_digest, identity, req_ref)) |_| {
            return;
        } else |err| switch (err) {
            error.InvalidTrustPolicy, error.UnsupportedIdentityPolicy => return err,
            else => last_err = err,
        }
    }
    return last_err;
}

pub fn verifyAttachment(client: *registry.Client, pub_key: Ecdsa.PublicKey, expected_digest: Bytes, identity: SignedIdentity, req_ref: registry.Reference) !void {
    return verifyAttachmentScoped(client, pub_key, expected_digest, null, identity, req_ref);
}

pub fn verifyAttachmentScoped(
    client: *registry.Client,
    pub_key: Ecdsa.PublicKey,
    expected_digest: Bytes,
    selected_sub_digest: ?Bytes,
    identity: SignedIdentity,
    req_ref: registry.Reference,
) !void {
    try Content.validate(expected_digest);
    if (verifySingleAttachment(client, pub_key, expected_digest, identity, req_ref)) |_| {
        return;
    } else |top_err| {
        switch (top_err) {
            error.SignatureRequired, error.InvalidImageSignature, error.SignatureIdentityMismatch => {},
            else => return top_err,
        }
        if (selected_sub_digest) |sub_digest| {
            try verifySingleAttachment(client, pub_key, sub_digest, identity, req_ref);
            return;
        }
        const fetched = client.get(.manifests, expected_digest, null, image.max_json) catch return top_err;
        if (!eq(&fetched.content.digest, expected_digest)) return error.DigestMismatch;
        const doc = std.json.parseFromSliceLeaky(image.Document, client.arena, fetched.data, .{ .ignore_unknown_fields = true }) catch return top_err;
        const entries = doc.manifests orelse return top_err;
        if (entries.len == 0) return top_err;
        if (entries.len > max_index_entries) return error.TooManyManifests;
        for (entries) |entry| {
            try verifySingleAttachment(client, pub_key, entry.digest, identity, req_ref);
        }
    }
}

fn matchPrefixScopes(arena: mem.Allocator, scopes: std.json.ObjectMap, start_scope: Bytes) !?[]const Rule {
    var cur = start_scope;
    var depth: u32 = 0;
    while (depth < 128) : (depth += 1) {
        if (scopes.get(cur)) |hit| return try parseRules(arena, hit);
        const slash = mem.lastIndexOfScalar(u8, cur, '/') orelse break;
        if (slash == 0) {
            if (scopes.get("/")) |hit| return try parseRules(arena, hit);
            break;
        }
        cur = cur[0..slash];
    }
    return null;
}

fn selectRules(arena: mem.Allocator, policy: PolicyFile, transport_name: Bytes, ref: ?registry.Reference, scope_keys: []const Bytes) ![]const Rule {
    if (policy.transports) |tr_val| {
        if (tr_val != .object) return error.InvalidTrustPolicy;
        if (tr_val.object.get(transport_name)) |scopes_val| {
            if (scopes_val != .object) return error.InvalidTrustPolicy;
            const scopes = scopes_val.object;
            if (ref) |r| {
                const pub_exact = try canonicalPublicRef(arena, r);
                if (scopes.get(pub_exact)) |hit| return parseRules(arena, hit);
                const exact = try r.canonical(arena);
                if (scopes.get(exact)) |hit| return parseRules(arena, hit);
                const pub_host = publicHost(r.host);
                if (!eq(pub_host, r.host)) {
                    if (try matchPrefixScopes(arena, scopes, try arena.print("{s}/{s}", .{ pub_host, r.repository }))) |rules| return rules;
                    if (scopes.get(pub_host)) |hit| return parseRules(arena, hit);
                }
                if (try matchPrefixScopes(arena, scopes, try arena.print("{s}/{s}", .{ r.host, r.repository }))) |rules| return rules;
                if (scopes.get(r.host)) |hit| return parseRules(arena, hit);
            }
            for (scope_keys) |key| {
                if (key.len == 0) continue;
                if (scopes.get(key)) |hit| return parseRules(arena, hit);
            }
            for (scope_keys) |key| {
                if (key.len == 0) continue;
                if (try matchPrefixScopes(arena, scopes, key)) |rules| return rules;
            }
            if (scopes.get("")) |hit| return parseRules(arena, hit);
        }
    }
    return policy.default;
}

fn parseRules(arena: mem.Allocator, val: std.json.Value) ![]const Rule {
    const raw = try std.json.Stringify.valueAlloc(arena, val, .{});
    return std.json.parseFromSliceLeaky([]const Rule, arena, raw, .{ .ignore_unknown_fields = true }) catch error.InvalidTrustPolicy;
}

fn loadSelectedRules(
    init: std.process.Init,
    policy_path: ?Bytes,
    transport_name: Bytes,
    ref: ?registry.Reference,
    scope_keys: []const Bytes,
) !?[]const Rule {
    const arena = init.arena.allocator();
    const chosen_path = if (policy_path) |p| p else blk: {
        const default_path = try std.fs.path.join(arena, &.{ try files.base(init, .config), "policy.json" });
        Dir.cwd().access(init.io, default_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        break :blk default_path;
    };
    const policy_bytes = try files.readRegular(init, .cwd(), chosen_path, 512 * 1024);
    const policy = std.json.parseFromSliceLeaky(PolicyFile, arena, policy_bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidTrustPolicy;
    const rules = try selectRules(arena, policy, transport_name, ref, scope_keys);
    if (rules.len == 0) return error.InvalidTrustPolicy;
    return rules;
}

/// Evaluates policy rejection and rule validity before network requests.
/// Returns `true` when remote signature verification is required.
pub fn precheckPolicy(
    init: std.process.Init,
    policy_path: ?Bytes,
    transport_name: Bytes,
    ref: ?registry.Reference,
    scope_keys: []const Bytes,
) !bool {
    const rules = (try loadSelectedRules(init, policy_path, transport_name, ref, scope_keys)) orelse return false;
    var need_signature = false;
    for (rules) |rule| {
        if (eq(rule.type, "insecureAcceptAnything")) continue;
        if (eq(rule.type, "reject")) return error.PolicyRejectedImage;
        if (eq(rule.type, "sigstoreSigned") or eq(rule.type, "signedBy")) {
            if (!eq(transport_name, "docker") or ref == null) return error.PolicyRejectedImage;
            need_signature = true;
            continue;
        }
        return error.UnsupportedTrustPolicyType;
    }
    return need_signature;
}

pub fn checkPolicy(
    init: std.process.Init,
    policy_path: ?Bytes,
    transport_name: Bytes,
    ref: ?registry.Reference,
    client: ?*registry.Client,
    manifest_digest: Bytes,
) !void {
    return verifyPolicy(init, policy_path, transport_name, ref, client, manifest_digest, null, &.{});
}

pub fn verifyPolicy(
    init: std.process.Init,
    policy_path: ?Bytes,
    transport_name: Bytes,
    ref: ?registry.Reference,
    client: ?*registry.Client,
    manifest_digest: Bytes,
    selected_sub_digest: ?Bytes,
    scope_keys: []const Bytes,
) !void {
    const arena = init.arena.allocator();
    const rules = (try loadSelectedRules(init, policy_path, transport_name, ref, scope_keys)) orelse return;
    for (rules) |rule| {
        if (eq(rule.type, "insecureAcceptAnything")) continue;
        if (eq(rule.type, "reject")) return error.PolicyRejectedImage;
        if (eq(rule.type, "signedBy")) {
            const c = client orelse return error.PolicyRejectedImage;
            const r = ref orelse return error.PolicyRejectedImage;
            if (!eq(rule.keyType orelse "", "GPGKeys")) return error.UnsupportedTrustPolicyType;
            const kd: ?Bytes = if (rule.keyData) |raw_kd| blk: {
                const dec = std.base64.standard.Decoder;
                const len = dec.calcSizeForSlice(raw_kd) catch return error.InvalidTrustPolicy;
                const buf = try arena.alloc(u8, len);
                dec.decode(buf, raw_kd) catch return error.InvalidTrustPolicy;
                break :blk buf;
            } else null;
            try verifyGpgAttachmentScoped(init, c, manifest_digest, selected_sub_digest, rule.keyPath, kd, rule.gpgIdentity, rule.signedIdentity orelse .{}, r);
            continue;
        }
        if (eq(rule.type, "sigstoreSigned")) {
            const c = client orelse return error.PolicyRejectedImage;
            const r = ref orelse return error.PolicyRejectedImage;
            if (rule.fulcio) |fp| {
                const x509 = @import("trust_x509.zig");
                if (fp.oidcIssuer.len == 0) return error.InvalidTrustPolicy;
                if (fp.caPath != null and fp.caData != null) return error.InvalidTrustPolicy;
                const ca_pem_override: ?Bytes = if (fp.caData) |raw_ca| blk: {
                    const dec = std.base64.standard.Decoder;
                    const len = dec.calcSizeForSlice(raw_ca) catch return error.InvalidTrustPolicy;
                    const buf = try arena.alloc(u8, len);
                    dec.decode(buf, raw_ca) catch return error.InvalidTrustPolicy;
                    break :blk buf;
                } else null;
                var id_count: u8 = 0;
                if (fp.subjectURI != null) id_count += 1;
                if (fp.subjectEmail != null) id_count += 1;
                if (fp.subjectURIPrefix != null) id_count += 1;
                if (id_count != 1) return error.InvalidTrustPolicy;
                const want_id: x509.Identity = if (fp.subjectURI) |u| blk: {
                    if (u.len == 0) return error.InvalidTrustPolicy;
                    break :blk .{ .exact = u };
                } else if (fp.subjectEmail) |e| blk: {
                    if (e.len == 0) return error.InvalidTrustPolicy;
                    break :blk .{ .exact = e };
                } else if (fp.subjectURIPrefix) |p| blk: {
                    if (p.len == 0) return error.InvalidTrustPolicy;
                    break :blk .{ .prefix = p };
                } else unreachable;
                try verifyFulcioAttachmentScoped(init, c, manifest_digest, selected_sub_digest, null, null, fp.caPath, ca_pem_override, want_id, fp.oidcIssuer, rule.signedIdentity orelse .{}, r);
                continue;
            }
            const pem = if (rule.keyPath) |kp|
                try files.readRegular(init, .cwd(), kp, 65536)
            else if (rule.keyData) |kd| blk: {
                const dec = std.base64.standard.Decoder;
                const len = dec.calcSizeForSlice(kd) catch return error.InvalidTrustPolicy;
                const buf = try arena.alloc(u8, len);
                dec.decode(buf, kd) catch return error.InvalidTrustPolicy;
                break :blk buf;
            } else return error.InvalidTrustPolicy;
            const pub_key = try parsePublicKey(arena, pem);
            try verifyAttachmentScoped(c, pub_key, manifest_digest, selected_sub_digest, rule.signedIdentity orelse .{}, r);
            continue;
        }
        return error.UnsupportedTrustPolicyType;
    }
}

test "ECDSA P-256 sigstore SPKI key parsing, signature verification and policy matching" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const arena = temp.allocator();
    const io = std.testing.io;

    // Parse an authentic Skopeo 1.13.3 SPKI P-256 public key PEM.
    const skopeo_pub_pem =
        \\-----BEGIN PUBLIC KEY-----
        \\MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEhqo8+eOgKYvQJIzl1WB6OMYytDjM
        \\aYgDK5rjB7EnLvCu8Xp3sd5Kyq7WqgwVMBWImX8wJlO1sbBmO0mVDiUtkQ==
        \\-----END PUBLIC KEY-----
    ;
    _ = try parsePublicKey(arena, skopeo_pub_pem);

    const kp = Ecdsa.KeyPair.generate(io);
    const wrong_kp = Ecdsa.KeyPair.generate(io);
    const exported_pem = try formatPublicKeyPem(arena, kp.public_key);
    const parsed_pub = try parsePublicKey(arena, exported_pem);

    const digest = "sha256:9b5676275214247e2191a20f217a8d463a34fa3ce15476ddc68d6ab3c63cc285";
    const ref = try registry.Reference.parse(arena, "127.0.0.1:5000/team/app:v1");
    const signed = try signPayload(arena, io, kp, "127.0.0.1:5000/team/app:v1", digest);

    try verifyPayloadBytes(arena, parsed_pub, signed.payload, signed.signature_b64, digest, .{}, ref);
    try std.testing.expectError(
        error.InvalidImageSignature,
        verifyPayloadBytes(arena, wrong_kp.public_key, signed.payload, signed.signature_b64, digest, .{}, ref),
    );
    const other_ref = try registry.Reference.parse(arena, "127.0.0.1:5000/team/other:v1");
    try std.testing.expectError(
        error.SignatureIdentityMismatch,
        verifyPayloadBytes(arena, parsed_pub, signed.payload, signed.signature_b64, digest, .{ .type = "matchRepository" }, other_ref),
    );

    // Verify docker.io <-> registry-1.docker.io canonical equivalence in both signedIdentity and policy scopes.
    const hub_ref = try registry.Reference.parse(arena, "alpine:3.20");
    const hub_signed = try signPayload(arena, io, kp, "docker.io/library/alpine:3.20", digest);
    try verifyPayloadBytes(arena, parsed_pub, hub_signed.payload, hub_signed.signature_b64, digest, .{ .type = "matchExact" }, hub_ref);

    const pol_raw =
        \\{"default":[{"type":"insecureAcceptAnything"}],"transports":{"docker":{"docker.io/library":[{"type":"reject"}]},"dir":{"/srv/forbidden":[{"type":"reject"}]}}}
    ;
    const pol = try std.json.parseFromSliceLeaky(PolicyFile, arena, pol_raw, .{ .ignore_unknown_fields = true });
    const hub_rules = try selectRules(arena, pol, "docker", hub_ref, &.{});
    try std.testing.expectEqualStrings("reject", hub_rules[0].type);
    const dir_rules = try selectRules(arena, pol, "dir", null, &.{"/srv/forbidden/sub"});
    try std.testing.expectEqualStrings("reject", dir_rules[0].type);
}
