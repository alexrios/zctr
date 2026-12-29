//! Keyless Sigstore/Fulcio X.509 certificate chain verification, DER SAN and
//! OIDC Issuer OID extraction, and ephemeral ECDSA P-256 signing via Fulcio.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Bytes = []const u8;
const Cert = std.crypto.Certificate;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Content = @import("content.zig");
const trust = @import("trust.zig");
const eq = @import("options.zig").eq;

const oid_san = [_]u8{ 0x55, 0x1d, 0x11 }; // 2.5.29.17
const oid_fulcio_issuer_v1 = [_]u8{ 0x2b, 0x06, 0x01, 0x04, 0x01, 0x83, 0xbf, 0x30, 0x01, 0x01 }; // 1.3.6.1.4.1.57264.1.1
const oid_fulcio_issuer_v2 = [_]u8{ 0x2b, 0x06, 0x01, 0x04, 0x01, 0x83, 0xbf, 0x30, 0x01, 0x08 }; // 1.3.6.1.4.1.57264.1.8

pub const Identity = union(enum) {
    exact: Bytes,
    prefix: Bytes,
};

pub const Extensions = struct {
    san_uri: ?Bytes = null,
    san_email: ?Bytes = null,
    oidc_issuer: ?Bytes = null,

    pub fn matchesIdentity(self: Extensions, want: Bytes) bool {
        return self.matches(.{ .exact = want });
    }

    pub fn matches(self: Extensions, want: Identity) bool {
        switch (want) {
            .exact => |w| {
                if (self.san_uri) |u| if (eq(u, w)) return true;
                if (self.san_email) |e| if (eq(e, w)) return true;
                return false;
            },
            .prefix => |p| {
                if (p.len == 0) return false;
                if (self.san_uri) |u| if (mem.startsWith(u8, u, p)) return true;
                if (self.san_email) |e| if (mem.startsWith(u8, e, p)) return true;
                return false;
            },
        }
    }
};

pub const PemCerts = [][]u8;

pub fn parsePemCerts(arena: mem.Allocator, pem: Bytes) !PemCerts {
    const hdr = "-----BEGIN CERTIFICATE-----";
    const ftr = "-----END CERTIFICATE-----";
    var out: std.ArrayList([]u8) = .empty;
    var rest = pem;
    while (mem.find(u8, rest, hdr)) |start| {
        const after_hdr = rest[start + hdr.len ..];
        const end = mem.find(u8, after_hdr, ftr) orelse return error.InvalidCertificatePem;
        const body_raw = after_hdr[0..end];
        rest = after_hdr[end + ftr.len ..];
        var clean: std.ArrayList(u8) = .empty;
        for (body_raw) |c| {
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
            try clean.append(arena, c);
        }
        const dec = std.base64.standard.Decoder;
        const n = dec.calcSizeForSlice(clean.items) catch return error.InvalidCertificatePem;
        const der = try arena.alloc(u8, n);
        dec.decode(der, clean.items) catch return error.InvalidCertificatePem;
        try out.append(arena, der);
    }
    return out.items;
}

const DerNode = struct {
    tag: u8,
    content: Bytes,
    next: usize,
};

fn readDer(data: Bytes, pos: usize) ?DerNode {
    if (pos + 2 > data.len) return null;
    const tag = data[pos];
    var idx = pos + 1;
    var len: usize = 0;
    const l0 = data[idx];
    idx += 1;
    if (l0 < 0x80) {
        len = l0;
    } else if (l0 == 0x80) {
        return null; // indefinite length not valid in DER
    } else {
        const nbytes: usize = l0 & 0x7f;
        if (nbytes > 4 or idx + nbytes > data.len) return null;
        for (data[idx .. idx + nbytes]) |b| len = (len << 8) | b;
        idx += nbytes;
    }
    if (idx + len > data.len) return null;
    return .{ .tag = tag, .content = data[idx .. idx + len], .next = idx + len };
}

pub fn extractExtensions(cert_der: Bytes) !Extensions {
    var out: Extensions = .{};
    const top = readDer(cert_der, 0) orelse return error.InvalidCertificateDer;
    if (top.tag != 0x30) return error.InvalidCertificateDer;
    const tbs = readDer(top.content, 0) orelse return error.InvalidCertificateDer;
    if (tbs.tag != 0x30) return error.InvalidCertificateDer;
    var pos: usize = 0;
    while (readDer(tbs.content, pos)) |field| {
        pos = field.next;
        if (field.tag != 0xa3) continue; // extensions [3] EXPLICIT
        const seq = readDer(field.content, 0) orelse return error.InvalidCertificateDer;
        if (seq.tag != 0x30) return error.InvalidCertificateDer;
        var epos: usize = 0;
        while (readDer(seq.content, epos)) |ext| {
            epos = ext.next;
            if (ext.tag != 0x30) continue;
            const id_node = readDer(ext.content, 0) orelse continue;
            if (id_node.tag != 0x06) continue;
            var vnode = readDer(ext.content, id_node.next) orelse continue;
            if (vnode.tag == 0x01) { // optional critical BOOLEAN
                vnode = readDer(ext.content, vnode.next) orelse continue;
            }
            if (vnode.tag != 0x04) continue; // extnValue OCTET STRING
            if (mem.eql(u8, id_node.content, &oid_san)) {
                const gn_seq = readDer(vnode.content, 0) orelse continue;
                if (gn_seq.tag != 0x30) continue;
                var spos: usize = 0;
                while (readDer(gn_seq.content, spos)) |gn| {
                    spos = gn.next;
                    if (gn.tag == 0x86 and out.san_uri == null) out.san_uri = gn.content;
                    if (gn.tag == 0x81 and out.san_email == null) out.san_email = gn.content;
                }
            } else if (mem.eql(u8, id_node.content, &oid_fulcio_issuer_v2)) {
                if (readDer(vnode.content, 0)) |utf8| {
                    if (utf8.tag == 0x0c) out.oidc_issuer = utf8.content;
                }
            } else if (mem.eql(u8, id_node.content, &oid_fulcio_issuer_v1)) {
                if (out.oidc_issuer == null) out.oidc_issuer = vnode.content;
            }
        }
        break;
    }
    return out;
}

pub fn verifyChainAndClaims(
    arena: mem.Allocator,
    leaf_pem: Bytes,
    chain_pem: Bytes,
    ca_pem: Bytes,
    now_sec: i64,
    want_identity: ?Identity,
    want_issuer: ?Bytes,
) !Ecdsa.PublicKey {
    const leaves = try parsePemCerts(arena, leaf_pem);
    if (leaves.len == 0) return error.InvalidCertificatePem;
    const leaf_der = leaves[0];
    const leaf_parsed = Cert.parse(.{ .buffer = leaf_der, .index = 0 }) catch return error.InvalidCertificateDer;

    const chain_ders = if (chain_pem.len > 0) try parsePemCerts(arena, chain_pem) else &.{};
    const root_ders = try parsePemCerts(arena, ca_pem);
    if (root_ders.len == 0) return error.MissingCaRoots;

    // Combine leaf tail + chain into intermediates list.
    var intermediates: std.ArrayList(Cert.Parsed) = .empty;
    for (leaves[1..]) |d| {
        if (Cert.parse(.{ .buffer = d, .index = 0 })) |p| try intermediates.append(arena, p) else |_| {}
    }
    for (chain_ders) |d| {
        if (Cert.parse(.{ .buffer = d, .index = 0 })) |p| try intermediates.append(arena, p) else |_| {}
    }
    var roots: std.ArrayList(Cert.Parsed) = .empty;
    for (root_ders) |d| {
        if (Cert.parse(.{ .buffer = d, .index = 0 })) |p| try roots.append(arena, p) else |_| {}
    }

    // Walk up the chain (bounded to depth 8) until a trusted root verifies the signature.
    var current = leaf_parsed;
    var verified = false;
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        var found_root = false;
        for (roots.items) |r| {
            if (current.verify(r, now_sec)) |_| {
                found_root = true;
                break;
            } else |_| {}
        }
        if (found_root) {
            verified = true;
            break;
        }
        var found_inter = false;
        for (intermediates.items) |inter| {
            if (mem.eql(u8, inter.certificate.buffer, current.certificate.buffer)) continue;
            if (current.verify(inter, now_sec)) |_| {
                current = inter;
                found_inter = true;
                break;
            } else |_| {}
        }
        if (!found_inter) break;
    }
    if (!verified) return error.CertificateVerificationFailed;

    const exts = try extractExtensions(leaf_der);
    if (want_issuer) |issuer| {
        const got = exts.oidc_issuer orelse return error.OidcIssuerMismatch;
        if (!eq(got, issuer)) return error.OidcIssuerMismatch;
    }
    if (want_identity) |ident| {
        if (!exts.matches(ident)) return error.CertificateIdentityMismatch;
    }

    switch (leaf_parsed.pub_key_algo) {
        .X9_62_id_ecPublicKey => |curve| {
            if (curve != .X9_62_prime256v1) return error.UnsupportedCertificateKey;
        },
        else => return error.UnsupportedCertificateKey,
    }
    return Ecdsa.PublicKey.fromSec1(leaf_parsed.pubKey()) catch error.InvalidPublicKey;
}

fn jwtSubject(arena: mem.Allocator, token: Bytes) !Bytes {
    var parts = mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return error.InvalidOidcToken;
    const payload_b64 = parts.next() orelse return error.InvalidOidcToken;
    const dec = std.base64.url_safe_no_pad.Decoder;
    const n = dec.calcSizeForSlice(payload_b64) catch return error.InvalidOidcToken;
    const raw = try arena.alloc(u8, n);
    dec.decode(raw, payload_b64) catch return error.InvalidOidcToken;
    const Claims = struct { sub: ?Bytes = null, email: ?Bytes = null };
    const claims = std.json.parseFromSliceLeaky(Claims, arena, raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidOidcToken;
    return claims.sub orelse claims.email orelse return error.InvalidOidcToken;
}

pub fn fetchFulcioCert(
    init: std.process.Init,
    fulcio_url: Bytes,
    oidc_token: Bytes,
    kp: Ecdsa.KeyPair,
) !struct { leaf_pem: Bytes, chain_pem: Bytes } {
    const arena = init.arena.allocator();
    const io = init.io;
    const subject = try jwtSubject(arena, oidc_token);
    var noise: [Ecdsa.noise_length]u8 = undefined;
    try io.randomSecure(&noise);
    defer std.crypto.secureZero(u8, &noise);
    const pop_sig = kp.sign(subject, noise) catch return error.SigningFailed;
    var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const pop_der = pop_sig.toDer(&der_buf);
    const enc = std.base64.standard.Encoder;
    const pop_b64 = try arena.alloc(u8, enc.calcSize(pop_der.len));
    _ = enc.encode(pop_b64, pop_der);
    const pub_pem = try trust.formatPublicKeyPem(arena, kp.public_key);

    const req_body = try std.json.Stringify.valueAlloc(arena, .{
        .publicKeyRequest = .{
            .publicKey = .{ .algorithm = "ECDSA", .content = pub_pem },
            .proofOfPossession = pop_b64,
        },
    }, .{});

    const base = mem.trimEnd(u8, fulcio_url, "/");
    const uri = try std.Uri.parse(try arena.print("{s}/api/v2/signingCert", .{base}));
    const auth = try arena.print("Bearer {s}", .{oidc_token});

    var client = std.http.Client{ .allocator = arena, .io = io };
    defer client.deinit();
    var body_out: Io.Writer.Allocating = .init(arena);
    const res = try client.fetch(.{
        .location = .{ .uri = uri },
        .method = .POST,
        .payload = req_body,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "authorization", .value = auth },
        },
        .response_writer = &body_out.writer,
    });
    if (res.status != .ok and res.status != .created) return error.FulcioSigningFailed;
    const raw = body_out.written();

    const FulcioResp = struct {
        signedCertificateEmbeddedSct: ?struct {
            chain: struct { certificates: []const Bytes },
        } = null,
        signedCertificateDetachedSct: ?struct {
            chain: struct { certificates: []const Bytes },
        } = null,
    };
    if (std.json.parseFromSliceLeaky(FulcioResp, arena, raw, .{ .ignore_unknown_fields = true })) |parsed| {
        const certs = if (parsed.signedCertificateEmbeddedSct) |e|
            e.chain.certificates
        else if (parsed.signedCertificateDetachedSct) |d|
            d.chain.certificates
        else
            return error.InvalidFulcioResponse;
        if (certs.len == 0) return error.InvalidFulcioResponse;
        var chain_buf = Io.Writer.Allocating.init(arena);
        for (certs[1..]) |c| try chain_buf.writer.writeAll(c);
        return .{ .leaf_pem = certs[0], .chain_pem = chain_buf.written() };
    } else |_| {
        return error.InvalidFulcioResponse;
    }
}

pub fn loadCaBundle(init: std.process.Init, ca_roots_path: ?Bytes) !Bytes {
    const files = @import("files.zig");
    if (ca_roots_path) |p| return files.readRegular(init, .cwd(), p, 4 * 1024 * 1024);
    for ([_]Bytes{ "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt" }) |sys_path| {
        if (files.readRegular(init, .cwd(), sys_path, 4 * 1024 * 1024)) |data| return data else |_| {}
    }
    return error.MissingCaRoots;
}

test "trust_x509 extracts SAN URI/email and Fulcio OIDC Issuer v1/v2 OIDs" {
    // Minimal synthetic X.509 DER structure containing only tbsCertificate -> [3] extensions.
    const uri = "https://github.com/alexrios/zctr";
    const iss = "https://token.actions.githubusercontent.com";
    var san_gn: [2 + uri.len]u8 = undefined;
    san_gn[0] = 0x86;
    san_gn[1] = @intCast(uri.len);
    @memcpy(san_gn[2..], uri);

    var san_seq: [2 + san_gn.len]u8 = undefined;
    san_seq[0] = 0x30;
    san_seq[1] = @intCast(san_gn.len);
    @memcpy(san_seq[2..], &san_gn);

    var ext_san_val: [2 + san_seq.len]u8 = undefined;
    ext_san_val[0] = 0x04;
    ext_san_val[1] = @intCast(san_seq.len);
    @memcpy(ext_san_val[2..], &san_seq);

    var ext_san_oid: [2 + oid_san.len]u8 = undefined;
    ext_san_oid[0] = 0x06;
    ext_san_oid[1] = oid_san.len;
    @memcpy(ext_san_oid[2..], &oid_san);

    var ext_san: [2 + ext_san_oid.len + ext_san_val.len]u8 = undefined;
    ext_san[0] = 0x30;
    ext_san[1] = @intCast(ext_san_oid.len + ext_san_val.len);
    @memcpy(ext_san[2..][0..ext_san_oid.len], &ext_san_oid);
    @memcpy(ext_san[2 + ext_san_oid.len ..], &ext_san_val);

    var iss_utf8: [2 + iss.len]u8 = undefined;
    iss_utf8[0] = 0x0c;
    iss_utf8[1] = @intCast(iss.len);
    @memcpy(iss_utf8[2..], iss);

    var ext_iss_val: [2 + iss_utf8.len]u8 = undefined;
    ext_iss_val[0] = 0x04;
    ext_iss_val[1] = @intCast(iss_utf8.len);
    @memcpy(ext_iss_val[2..], &iss_utf8);

    var ext_iss_oid: [2 + oid_fulcio_issuer_v2.len]u8 = undefined;
    ext_iss_oid[0] = 0x06;
    ext_iss_oid[1] = oid_fulcio_issuer_v2.len;
    @memcpy(ext_iss_oid[2..], &oid_fulcio_issuer_v2);

    var ext_iss: [2 + ext_iss_oid.len + ext_iss_val.len]u8 = undefined;
    ext_iss[0] = 0x30;
    ext_iss[1] = @intCast(ext_iss_oid.len + ext_iss_val.len);
    @memcpy(ext_iss[2..][0..ext_iss_oid.len], &ext_iss_oid);
    @memcpy(ext_iss[2 + ext_iss_oid.len ..], &ext_iss_val);

    const exts_body_len = ext_san.len + ext_iss.len;
    var exts_seq: [2 + exts_body_len]u8 = undefined;
    exts_seq[0] = 0x30;
    exts_seq[1] = @intCast(exts_body_len);
    @memcpy(exts_seq[2..][0..ext_san.len], &ext_san);
    @memcpy(exts_seq[2 + ext_san.len ..], &ext_iss);

    var tag3: [2 + exts_seq.len]u8 = undefined;
    tag3[0] = 0xa3;
    tag3[1] = @intCast(exts_seq.len);
    @memcpy(tag3[2..], &exts_seq);

    var tbs: [2 + tag3.len]u8 = undefined;
    tbs[0] = 0x30;
    tbs[1] = @intCast(tag3.len);
    @memcpy(tbs[2..], &tag3);

    var cert: [3 + tbs.len]u8 = undefined;
    cert[0] = 0x30;
    cert[1] = 0x81;
    cert[2] = @intCast(tbs.len);
    @memcpy(cert[3..], &tbs);

    const got = try extractExtensions(&cert);
    try std.testing.expect(got.matchesIdentity(uri));
    try std.testing.expect(got.matches(.{ .prefix = "https://github.com/alexrios/" }));
    try std.testing.expect(!got.matches(.{ .prefix = "https://github.com/other/" }));
    try std.testing.expect(!got.matches(.{ .prefix = "" }));
    try std.testing.expectEqualStrings(iss, got.oidc_issuer.?);
}
