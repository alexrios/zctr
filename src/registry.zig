const std = @import("std");
const auth_store = @import("auth.zig");
const Content = @import("content.zig");
const mem = std.mem;
const ascii = std.ascii;
const Allocator = mem.Allocator;
const Bytes = []const u8;

pub const Reference = struct {
    host: Bytes,
    repository: Bytes,
    selector: Bytes,

    pub fn canonical(self: Reference, arena: Allocator) !Bytes {
        const separator: u8 = if (mem.startsWith(u8, self.selector, "sha256:")) '@' else ':';
        return arena.print("{s}/{s}{c}{s}", .{ self.host, self.repository, separator, self.selector });
    }

    pub fn parse(arena: Allocator, input: Bytes) !Reference {
        var name = input;
        var selector: Bytes = "latest";
        if (mem.cutScalar(u8, name, '@')) |pair| {
            name = pair[0];
            selector = pair[1];
            try Content.validate(selector);
        }
        var host: Bytes = "registry-1.docker.io";
        if (mem.cutScalar(u8, name, '/')) |pair| {
            if (mem.findAny(u8, pair[0], ".:") != null or mem.eql(u8, pair[0], "localhost")) {
                if (!mem.eql(u8, pair[0], "docker.io")) host = pair[0];
                name = pair[1];
            }
        }
        if (mem.cutScalarLast(u8, name, ':')) |pair| {
            name = pair[0];
            const tag = pair[1];
            if (tag.len == 0 or tag.len > 128 or tag[0] == '.' or tag[0] == '-') return error.InvalidTag;
            for (tag) |c| if (!ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return error.InvalidTag;
            if (!mem.startsWith(u8, selector, "sha256:")) selector = tag;
        }
        if (mem.eql(u8, host, "registry-1.docker.io") and mem.findScalar(u8, name, '/') == null)
            name = try arena.print("library/{s}", .{name});
        if (mem.cutScalar(u8, host, ':')) |pair| {
            try std.Io.net.HostName.validate(pair[0]);
            for (pair[1]) |c| if (!ascii.isDigit(c)) return error.InvalidPort;
            const port = std.fmt.parseInt(u16, pair[1], 10) catch return error.InvalidPort;
            if (port == 0) return error.InvalidPort;
        } else try std.Io.net.HostName.validate(host);
        if (name.len > 255) return error.InvalidRepository;
        var parts = mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| {
            if (!validRepoSegment(part)) return error.InvalidRepository;
        }
        return .{ .host = host, .repository = name, .selector = selector };
    }
};

fn isLowerAlnum(c: u8) bool {
    return ascii.isLower(c) or ascii.isDigit(c);
}

/// Validates a repository path segment against OCI Distribution <name> grammar:
/// [a-z0-9]+((\.|_|__|-+)[a-z0-9]+)*
fn validRepoSegment(part: Bytes) bool {
    if (part.len == 0 or !isLowerAlnum(part[0])) return false;
    var i: usize = 0;
    while (i < part.len) {
        if (!isLowerAlnum(part[i])) return false;
        while (i < part.len and isLowerAlnum(part[i])) : (i += 1) {}
        if (i == part.len) return true;
        const sep = part[i];
        if (sep == '.') {
            i += 1;
        } else if (sep == '_') {
            i += 1;
            if (i < part.len and part[i] == '_') i += 1;
        } else if (sep == '-') {
            while (i < part.len and part[i] == '-') : (i += 1) {}
        } else return false;
        if (i == part.len or !isLowerAlnum(part[i])) return false;
    }
    return true;
}

/// Formats an OCI Distribution v1.1 Referrers Tag Schema tag from a digest:
/// <alg truncated to 32>-<encoded truncated to 64>, replacing disallowed chars with '-'.
pub fn referrersTag(arena: Allocator, digest: Bytes) !Bytes {
    const alg, const enc = mem.cutScalar(u8, digest, ':') orelse return error.InvalidDigest;
    if (alg.len == 0 or enc.len == 0 or !ascii.isAlphanumeric(alg[0])) return error.InvalidDigest;
    const alg_t = alg[0..@min(alg.len, 32)];
    const enc_t = enc[0..@min(enc.len, 64)];
    const out = try arena.alloc(u8, alg_t.len + 1 + enc_t.len);
    for (alg_t, 0..) |c, idx| out[idx] = if (isTagChar(c)) c else '-';
    out[alg_t.len] = '-';
    for (enc_t, 0..) |c, idx| out[alg_t.len + 1 + idx] = if (isTagChar(c)) c else '-';
    return out;
}

fn isTagChar(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
}

fn cleanMediaType(ct: ?Bytes) ?Bytes {
    const raw = ct orelse return null;
    const base = if (mem.cutScalar(u8, raw, ';')) |p| p[0] else raw;
    const trimmed = mem.trim(u8, base, " \t");
    return if (trimmed.len == 0) null else trimmed;
}

const accept = "application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, " ++
    "application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json";

pub const Client = struct {
    arena: Allocator,
    http: std.http.Client,
    ref: Reference,
    authorization: ?Bytes = null,
    credentials: ?Bytes = null,
    cfg: auth_store.Config,
    process: std.process.Init,
    warnings: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(process: std.process.Init, ref: Reference, cfg: auth_store.Config) Client {
        return .{ .process = process, .arena = process.arena.allocator(), .ref = ref, .cfg = cfg, .http = .{ .allocator = process.gpa, .io = process.io, .read_buffer_size = 32768 } };
    }

    const AuthScope = enum { login, pull, push, delete };

    fn allowForeignUri(self: Client, uri: std.Uri) !void {
        if (ascii.eqlIgnoreCase(uri.scheme, "https")) return requireHttps(uri);
        if (self.cfg.http and ascii.eqlIgnoreCase(uri.scheme, "http") and uri.user == null and uri.password == null and uri.host != null) {
            const raw_host = try uri.host.?.toRawMaybeAlloc(self.arena);
            if (mem.eql(u8, raw_host, "127.0.0.1") and (uri.port orelse 80) != 0) return;
        }
        return error.HttpsRequired;
    }

    fn emitWarnings(self: *Client, head: std.http.Client.Response.Head) void {
        if (@import("cli.zig").silent(self.process)) return;
        var total: usize = 0;
        var iter = head.iterateHeaders();
        while (iter.next()) |h| {
            if (!ascii.eqlIgnoreCase(h.name, "warning")) continue;
            if (total >= 4096) break;
            const take = @min(h.value.len, 4096 - total);
            total += take;
            const val = mem.trim(u8, h.value[0..take], " \t");
            // OCI Distribution allows only Warning: 299 - "<message>" (no warn-date).
            if (!mem.startsWith(u8, val, "299 - \"")) continue;
            const body_start = 7;
            var i: usize = body_start;
            var msg_buf: std.ArrayList(u8) = .empty;
            var closed = false;
            while (i < val.len) : (i += 1) {
                const c = val[i];
                if (c == '\\' and i + 1 < val.len) {
                    i += 1;
                    const esc = val[i];
                    msg_buf.append(self.arena, if (esc < 32 or esc == 127) ' ' else esc) catch return;
                } else if (c == '"') {
                    closed = true;
                    break;
                } else {
                    msg_buf.append(self.arena, if (c < 32 or c == 127) ' ' else c) catch return;
                }
            }
            if (!closed) continue;
            if (mem.trim(u8, val[i + 1 ..], " \t").len != 0) continue;
            if (msg_buf.items.len == 0 or self.warnings.count() >= 64) continue;
            const msg = self.arena.dupe(u8, msg_buf.items) catch return;
            const gop = self.warnings.getOrPut(self.arena, msg) catch return;
            if (!gop.found_existing) std.debug.print("warning: {s}\n", .{msg});
        }
    }

    fn authenticate(self: *Client, challenge: Bytes, scope: AuthScope, mount_from: ?Bytes) !Bytes {
        if (self.credentials == null) self.credentials = try auth_store.basic(self.process, self.cfg);
        if (ascii.startsWithIgnoreCase(challenge, "Basic ")) return self.credentials orelse error.RegistryLoginRequired;
        const repo = if (scope == .login) "" else self.ref.repository;
        const url = try tokenScope(self.arena, challenge, repo, scope, mount_from);
        const uri = try std.Uri.parse(url);
        const local = try self.cfg.matches(self.arena, uri);
        if (!local) try requireHttps(uri);
        if (!local and self.credentials != null) {
            const host = self.cfg.token_host orelse if (mem.eql(u8, self.cfg.host, "registry-1.docker.io")) "auth.docker.io" else return error.UntrustedTokenService;
            const service = auth_store.Config{ .host = host };
            if (!try service.matches(self.arena, uri)) return error.UntrustedTokenService;
        }
        return self.bearer(uri);
    }

    pub fn ping(self: *Client) !void {
        const uri = try std.Uri.parse(try self.arena.print("{s}/v2/", .{try self.cfg.url(self.arena)}));
        const result = try self.request(.GET, uri, null, "", true);
        if (result.status != .ok) return error.RegistryLoginFailed;
    }

    pub const Body = union(enum) {
        data: Bytes,
        blob: struct { file: std.Io.File, size: u64 },
    };
    pub const Reply = struct {
        status: std.http.Status,
        location: ?Bytes,
        digest: ?Bytes,
        content_type: ?Bytes = null,
        oci_subject: ?Bytes = null,
        oci_chunk_min_length: ?usize = null,
        range: ?Bytes = null,
        oci_filters_applied: ?Bytes = null,
    };
    pub const RequestOptions = struct {
        allow_foreign_host: bool = false,
        extra_headers: []const std.http.Header = &.{},
        mount_from: ?Bytes = null,
    };

    pub fn request(self: *Client, method: std.http.Method, uri: std.Uri, body: ?Body, mime: Bytes, login: bool) !Reply {
        return self.requestOpts(method, uri, body, mime, login, .{});
    }

    pub fn requestOpts(self: *Client, method: std.http.Method, uri: std.Uri, body: ?Body, mime: Bytes, login: bool, opts: RequestOptions) !Reply {
        var cur_method = method;
        var cur_uri = uri;
        var cur_body = body;
        var cur_mime = mime;
        var challenged = false;
        var redirects: usize = 0;
        while (true) {
            const same_origin = try self.cfg.matches(self.arena, cur_uri);
            if (!same_origin) {
                if (!opts.allow_foreign_host and redirects == 0) return error.RegistryOriginMismatch;
                try self.allowForeignUri(cur_uri);
            }
            const need_accept = (cur_method == .HEAD or cur_method == .DELETE) and mem.find(u8, cur_uri.path.percent_encoded, "/manifests/") != null;
            var hdrs: std.ArrayList(std.http.Header) = .empty;
            if (need_accept) try hdrs.append(self.arena, .{ .name = "Accept", .value = accept });
            try hdrs.appendSlice(self.arena, opts.extra_headers);
            const auth_hdr = if (same_origin) self.authorization else null;
            var req = try self.http.request(cur_method, cur_uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .authorization = if (auth_hdr) |v| .{ .override = v } else .omit,
                    .accept_encoding = .omit,
                    .content_type = if (cur_mime.len == 0) .omit else .{ .override = cur_mime },
                },
                .extra_headers = hdrs.items,
            });
            defer req.deinit();
            if (cur_body) |b| {
                const len = switch (b) {
                    .data => |v| v.len,
                    .blob => |v| v.size,
                };
                req.transfer_encoding = .{ .content_length = len };
                var buf: [65536]u8 = undefined;
                var writer = try req.sendBodyUnflushed(&buf);
                switch (b) {
                    .data => |v| try writer.writer.writeAll(v),
                    .blob => |v| {
                        var reader = v.file.reader(self.http.io, &.{});
                        if (try writer.writer.sendFileAll(&reader, .limited(v.size)) != v.size) return error.SizeMismatch;
                    },
                }
                try writer.end();
                try req.connection.?.flush();
            } else try req.sendBodiless();
            const response = try req.receiveHead(&.{});
            const head = response.head;
            self.emitWarnings(head);
            switch (head.status) {
                .unauthorized => {
                    if (challenged or !same_origin or redirects != 0) return error.RegistryUnauthorized;
                    const challenge = header(head, "www-authenticate") orelse return error.MissingAuthChallenge;
                    const scope: AuthScope = if (login) .login else if (cur_method == .DELETE) .delete else if (cur_method == .HEAD or cur_method == .GET) .pull else .push;
                    self.authorization = try self.authenticate(challenge, scope, opts.mount_from);
                    challenged = true;
                    continue;
                },
                .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                    if (redirects == 5) return error.TooManyRedirects;
                    const location = head.location orelse return error.MissingRedirectLocation;
                    var buf = try self.arena.alloc(u8, location.len + 8192);
                    @memcpy(buf[0..location.len], location);
                    cur_uri = try cur_uri.resolveInPlace(location.len, &buf);
                    if (head.status == .see_other) {
                        cur_method = .GET;
                        cur_body = null;
                        cur_mime = "";
                    }
                    redirects += 1;
                    continue;
                },
                else => {},
            }
            const chunk_min: ?usize = if (header(head, "oci-chunk-min-length")) |raw_min|
                std.fmt.parseInt(usize, mem.trim(u8, raw_min, " \t"), 10) catch null
            else
                null;
            return .{
                .status = head.status,
                .location = if (head.location) |v| try self.arena.dupe(u8, v) else null,
                .digest = if (header(head, "docker-content-digest")) |v| try self.arena.dupe(u8, v) else null,
                .content_type = if (cleanMediaType(head.content_type)) |v| try self.arena.dupe(u8, v) else null,
                .oci_subject = if (header(head, "oci-subject")) |v| try self.arena.dupe(u8, v) else null,
                .oci_chunk_min_length = chunk_min,
                .range = if (header(head, "range")) |v| try self.arena.dupe(u8, v) else null,
                .oci_filters_applied = if (header(head, "oci-filters-applied")) |v| try self.arena.dupe(u8, v) else null,
            };
        }
    }

    pub fn cancelUpload(self: *Client, uri: std.Uri) void {
        _ = self.requestOpts(.DELETE, uri, null, "", false, .{ .allow_foreign_host = true }) catch {};
    }

    pub fn headManifest(self: *Client, selector: Bytes) !?Bytes {
        const uri = try std.Uri.parse(try self.arena.print("{s}/v2/{s}/manifests/{s}", .{ try self.cfg.url(self.arena), self.ref.repository, selector }));
        const reply = try self.request(.HEAD, uri, null, "", false);
        if (reply.status == .not_found) return null;
        if (reply.status != .ok) return error.RegistryRequestFailed;
        if (reply.digest) |d| {
            try Content.validate(d);
            return d;
        }
        return null;
    }

    pub fn deleteManifest(self: *Client, selector: Bytes) !void {
        const uri = try std.Uri.parse(try self.arena.print("{s}/v2/{s}/manifests/{s}", .{ try self.cfg.url(self.arena), self.ref.repository, selector }));
        const reply = try self.request(.DELETE, uri, null, "", false);
        switch (reply.status) {
            .accepted, .ok, .no_content => {},
            .not_found => return error.RegistryObjectNotFound,
            .bad_request, .method_not_allowed => return error.RegistryDeleteUnsupported,
            else => return error.RegistryRequestFailed,
        }
    }

    pub const PageResult = struct {
        data: Bytes,
        next_link: ?Bytes,
        content_type: ?Bytes,
        oci_filters_applied: ?Bytes,
    };

    /// Fetches a discovery JSON page (tags/list or referrers) with redirect, auth and Warning support.
    /// Returns null on HTTP 404.
    pub fn getJsonPage(self: *Client, url: Bytes, limit: usize) !?PageResult {
        var uri = try std.Uri.parse(url);
        var challenged = false;
        var redirects: usize = 0;
        while (true) {
            const same_origin = try self.cfg.matches(self.arena, uri);
            if (!same_origin) try self.allowForeignUri(uri);
            const auth_hdr = if (same_origin) self.authorization else null;
            var req = try self.http.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .authorization = if (auth_hdr) |v| .{ .override = v } else .omit,
                    .accept_encoding = .omit,
                },
            });
            defer req.deinit();
            try req.sendBodiless();
            var response = try req.receiveHead(&.{});
            const head = response.head;
            self.emitWarnings(head);
            switch (head.status) {
                .unauthorized => {
                    if (challenged or !same_origin or redirects != 0) return error.RegistryUnauthorized;
                    const challenge = header(head, "www-authenticate") orelse return error.MissingAuthChallenge;
                    self.authorization = try self.authenticate(challenge, .pull, null);
                    challenged = true;
                    continue;
                },
                .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                    if (redirects == 5) return error.TooManyRedirects;
                    const location = head.location orelse return error.MissingRedirectLocation;
                    var buf = try self.arena.alloc(u8, location.len + 8192);
                    @memcpy(buf[0..location.len], location);
                    uri = try uri.resolveInPlace(location.len, &buf);
                    redirects += 1;
                    continue;
                },
                .not_found => return null,
                .ok => {},
                else => return error.RegistryRequestFailed,
            }
            const next = nextLink(self.arena, header(head, "link"));
            const ctype = if (cleanMediaType(head.content_type)) |v| try self.arena.dupe(u8, v) else null;
            const filters = if (header(head, "oci-filters-applied")) |v| try self.arena.dupe(u8, v) else null;
            var transfer: [8192]u8 = undefined;
            const raw = try response.reader(&transfer).allocRemaining(self.arena, .limited(limit));
            return .{ .data = raw, .next_link = next, .content_type = ctype, .oci_filters_applied = filters };
        }
    }

    pub fn listTags(self: *Client) ![]const Bytes {
        const origin = try self.cfg.url(self.arena);
        var next_path: ?Bytes = try self.arena.print("/v2/{s}/tags/list", .{self.ref.repository});
        var all: std.ArrayList(Bytes) = .empty;
        var pages: u32 = 0;
        while (next_path) |rel| : (pages += 1) {
            if (pages >= 128) return error.TooManyTagPages;
            const url = if (mem.startsWith(u8, rel, "http://") or mem.startsWith(u8, rel, "https://"))
                rel
            else if (mem.startsWith(u8, rel, "/"))
                try self.arena.print("{s}{s}", .{ origin, rel })
            else
                return error.RegistryOriginMismatch;
            const page = (try self.getJsonPage(url, 4 * 1024 * 1024)) orelse return error.RegistryObjectNotFound;
            next_path = page.next_link;
            const TagDoc = struct { tags: ?[]const Bytes = null };
            const parsed = try std.json.parseFromSliceLeaky(TagDoc, self.arena, page.data, .{ .ignore_unknown_fields = true });
            if (parsed.tags) |items| {
                if (all.items.len + items.len > 65536) return error.TooManyTags;
                for (items) |t| try all.append(self.arena, try self.arena.dupe(u8, t));
            }
        }
        return all.items;
    }

    pub const Kind = enum { manifests, blobs };
    pub const Result = struct { data: Bytes, content: Content, content_type: ?Bytes = null };

    pub fn get(self: *Client, kind: Kind, key: Bytes, file: ?std.Io.File, limit: usize) !Result {
        const url = try self.arena.print("{s}/v2/{s}/{t}/{s}", .{ try self.cfg.url(self.arena), self.ref.repository, kind, key });
        var uri = try std.Uri.parse(url);
        var challenged = false;
        var redirects: usize = 0;
        const existing: usize = if (file) |dest| @intCast(try dest.length(self.http.io)) else 0;
        const range = try self.arena.print("bytes={d}-", .{existing});
        while (true) {
            const same_origin = try self.cfg.matches(self.arena, uri);
            if (!same_origin) try self.allowForeignUri(uri);
            const auth = if (same_origin and redirects == 0) self.authorization else null;
            var req = try self.http.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .authorization = if (auth) |v| .{ .override = v } else .omit,
                    .accept_encoding = .omit,
                },
                .extra_headers = if (kind == .manifests) &.{.{ .name = "Accept", .value = accept }} else if (existing != 0) &.{.{ .name = "Range", .value = range }} else &.{},
            });
            defer req.deinit();
            try req.sendBodiless();
            var response = try req.receiveHead(&.{});
            const head = response.head;
            self.emitWarnings(head);
            switch (head.status) {
                .ok => if (existing != 0) try file.?.setLength(self.http.io, 0),
                .partial_content => {
                    if (existing == 0 or existing >= limit) return error.InvalidRegistryRange;
                    const value = header(head, "content-range") orelse return error.InvalidRegistryRange;
                    const required = try self.arena.print("bytes {d}-{d}/{d}", .{ existing, limit - 1, limit });
                    if (!mem.eql(u8, value, required)) return error.InvalidRegistryRange;
                },
                .range_not_satisfiable => {
                    if (file) |dest| try dest.setLength(self.http.io, 0);
                    return error.InvalidRegistryRange;
                },
                .unauthorized => {
                    if (challenged or !same_origin or redirects != 0) return error.RegistryUnauthorized;
                    const challenge = header(head, "www-authenticate") orelse return error.MissingAuthChallenge;
                    self.authorization = try self.authenticate(challenge, .pull, null);
                    challenged = true;
                    continue;
                },
                .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                    if (redirects == 5) return error.TooManyRedirects;
                    const location = head.location orelse return error.MissingRedirectLocation;
                    var buf = try self.arena.alloc(u8, location.len + 8192);
                    @memcpy(buf[0..location.len], location);
                    uri = try uri.resolveInPlace(location.len, &buf);
                    redirects += 1;
                    continue;
                },
                .not_found => return error.RegistryObjectNotFound,
                .too_many_requests => return error.RegistryRateLimited,
                else => {
                    std.debug.print("registry {s} returned HTTP {d}\n", .{ self.ref.host, @backingInt(head.status) });
                    return error.RegistryRequestFailed;
                },
            }
            if (head.content_length) |n| if (n > limit) return error.ContentTooLarge;
            const expected = if (header(head, "docker-content-digest")) |v| try self.arena.dupe(u8, v) else null;
            const ctype = if (cleanMediaType(head.content_type)) |v| try self.arena.dupe(u8, v) else null;
            var transfer: [8192]u8 = undefined;
            const body = response.reader(&transfer);
            var data: Bytes = "";
            const content = if (file) |dest| try Content.resumeCopy(self.http.io, body, dest, limit, if (head.status == .partial_content) existing else 0) else blk: {
                data = try body.allocRemaining(self.arena, .limited(limit));
                break :blk Content{ .size = data.len, .digest = Content.hash(data) };
            };
            if (expected) |digest| try content.check(digest, null);
            return .{ .data = data, .content = content, .content_type = ctype };
        }
    }

    fn bearer(self: *Client, uri: std.Uri) !Bytes {
        var req = try self.http.request(.GET, uri, .{ .redirect_behavior = .not_allowed, .headers = .{
            .authorization = if (self.credentials) |v| .{ .override = v } else .omit,
            .accept_encoding = .omit,
        } });
        defer req.deinit();
        try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        if (response.head.status != .ok) return error.RegistryTokenDenied;
        var transfer: [4096]u8 = undefined;
        const bytes = try response.reader(&transfer).allocRemaining(self.arena, .limited(64 * 1024));
        const Token = struct { token: ?Bytes = null, access_token: ?Bytes = null };
        const json = try std.json.parseFromSliceLeaky(Token, self.arena, bytes, .{ .ignore_unknown_fields = true });
        const token = json.token orelse json.access_token orelse return error.MissingToken;
        if (token.len == 0) return error.MissingToken;
        for (token) |c| if (c <= ' ' or c >= 127) return error.InvalidToken;
        return self.arena.print("Bearer {s}", .{token});
    }
};

fn header(head: std.http.Client.Response.Head, name: Bytes) ?Bytes {
    var iter = head.iterateHeaders();
    while (iter.next()) |h| if (ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

fn requireHttps(uri: std.Uri) !void {
    if (!ascii.eqlIgnoreCase(uri.scheme, "https") or uri.host == null or uri.user != null or uri.password != null)
        return error.HttpsRequired;
}

fn nextLink(arena: Allocator, link_header: ?Bytes) ?Bytes {
    const raw = link_header orelse return null;
    var parts = mem.splitScalar(u8, raw, ',');
    while (parts.next()) |entry| {
        if (mem.find(u8, entry, "rel=\"next\"") == null and mem.find(u8, entry, "rel=next") == null) continue;
        const start = mem.findScalar(u8, entry, '<') orelse continue;
        const end = mem.findScalarPos(u8, entry, start + 1, '>') orelse continue;
        return arena.dupe(u8, entry[start + 1 .. end]) catch null;
    }
    return null;
}

const BearerChallenge = struct {
    realm: Bytes,
    service: Bytes = "",
    scope: ?Bytes = null,
};

fn parseBearerChallenge(arena: Allocator, challenge: Bytes) !BearerChallenge {
    if (!ascii.startsWithIgnoreCase(challenge, "Bearer ")) return error.UnsupportedRegistryAuth;
    const raw = challenge[7..];
    var i: usize = 0;
    var realm: ?Bytes = null;
    var service: Bytes = "";
    var scope: ?Bytes = null;
    while (i < raw.len) {
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == ',')) : (i += 1) {}
        if (i >= raw.len) break;
        const key_start = i;
        while (i < raw.len and raw[i] != '=' and raw[i] != ',') : (i += 1) {}
        const key = mem.trim(u8, raw[key_start..i], " \t");
        if (i >= raw.len or raw[i] != '=') {
            while (i < raw.len and raw[i] != ',') : (i += 1) {}
            continue;
        }
        i += 1; // skip '='
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
        var value: Bytes = "";
        if (i < raw.len and raw[i] == '"') {
            i += 1;
            var val_buf: std.ArrayList(u8) = .empty;
            while (i < raw.len and raw[i] != '"') : (i += 1) {
                if (raw[i] == '\\' and i + 1 < raw.len) i += 1;
                try val_buf.append(arena, raw[i]);
            }
            if (i < raw.len and raw[i] == '"') i += 1;
            value = val_buf.items;
            while (i < raw.len and raw[i] != ',') : (i += 1) {}
        } else {
            const val_start = i;
            while (i < raw.len and raw[i] != ',') : (i += 1) {}
            value = mem.trim(u8, raw[val_start..i], " \t");
        }
        if (ascii.eqlIgnoreCase(key, "realm")) realm = value;
        if (ascii.eqlIgnoreCase(key, "service")) service = value;
        if (ascii.eqlIgnoreCase(key, "scope")) scope = value;
    }
    return .{ .realm = realm orelse return error.MissingTokenRealm, .service = service, .scope = scope };
}

fn tokenScope(arena: Allocator, challenge: Bytes, repository: Bytes, scope: Client.AuthScope, mount_from: ?Bytes) !Bytes {
    const parsed = try parseBearerChallenge(arena, challenge);
    const sep: u8 = if (mem.findScalar(u8, parsed.realm, '?') == null) '?' else '&';
    const component = std.Uri.Component{ .raw = parsed.service };
    if (repository.len == 0) return arena.print("{s}{c}service={f}", .{ parsed.realm, sep, std.fmt.alt(component, .formatEscaped) });
    const actions: Bytes = switch (scope) {
        .login, .pull => "pull",
        .push => "pull,push",
        .delete => "pull,push,delete",
    };
    if (mount_from) |src_repo| {
        if (!mem.eql(u8, src_repo, repository)) {
            return arena.print("{s}{c}service={f}&scope=repository:{s}:{s}&scope=repository:{s}:pull", .{
                parsed.realm, sep, std.fmt.alt(component, .formatEscaped), repository, actions, src_repo,
            });
        }
    }
    return arena.print("{s}{c}service={f}&scope=repository:{s}:{s}", .{
        parsed.realm, sep, std.fmt.alt(component, .formatEscaped), repository, actions,
    });
}

test "Docker Hub reference aliases and explicit registries" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Bytes{ "alpine", "library/alpine:latest", "docker.io/alpine", "docker.io/library/alpine:latest" }) |name| {
        const ref = try Reference.parse(arena.allocator(), name);
        try t.expectEqualStrings("registry-1.docker.io", ref.host);
        try t.expectEqualStrings("library/alpine", ref.repository);
        try t.expectEqualStrings("latest", ref.selector);
    }
    const ref = try Reference.parse(arena.allocator(), "example.org:5000/org/repo:3.21");
    try t.expectEqualStrings("example.org:5000", ref.host);
    try t.expectEqualStrings("org/repo", ref.repository);
    try t.expectEqualStrings("3.21", ref.selector);
    const digest = Content.hash("manifest");
    const pinned = try Reference.parse(arena.allocator(), try arena.allocator().print("alpine:latest@{s}", .{digest}));
    try t.expectEqualStrings(&digest, pinned.selector);
}

test "invalid references fail before contacting a registry" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.InvalidDigest, Reference.parse(arena.allocator(), "alpine@sha256:bad"));
    try t.expectError(error.InvalidRepository, Reference.parse(arena.allocator(), "docker.io/../alpine"));
    try t.expectError(error.InvalidTag, Reference.parse(arena.allocator(), "alpine:bad?tag"));
    try t.expectError(error.InvalidPort, Reference.parse(arena.allocator(), "example.org:99999/test"));
    try t.expectError(error.InvalidHostName, Reference.parse(arena.allocator(), "../alpine"));
}

test "authentication asks only for pull access and requires HTTPS" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const url = try tokenScope(arena.allocator(), "Bearer realm=\"https://auth.example.org/token\", service=\"a&b\",scope=\"repository:other:push,pull\"", "library/alpine", .pull, null);
    try t.expectEqualStrings("https://auth.example.org/token?service=a%26b&scope=repository:library/alpine:pull", url);
    const del = try tokenScope(arena.allocator(), "Bearer realm=\"https://auth.example.org/token\",service=\"reg\"", "library/alpine", .delete, null);
    try t.expectEqualStrings("https://auth.example.org/token?service=reg&scope=repository:library/alpine:pull,push,delete", del);
    try t.expectError(error.HttpsRequired, requireHttps(try std.Uri.parse("http://example.org/layer")));
    try t.expectError(error.HttpsRequired, requireHttps(try std.Uri.parse("https://user@example.org/layer")));
    try t.expectEqualStrings("/v2/app/tags/list?n=2&last=v1", nextLink(arena.allocator(), "</v2/app/tags/list?n=2&last=v1>; rel=\"next\"").?);
    try t.expect(nextLink(arena.allocator(), "</v2/app/tags/list>; rel=\"prev\"") == null);
}

test "repository name grammar matches OCI Distribution spec" {
    const t = std.testing;
    for ([_]Bytes{ "a", "alpine", "foo.bar", "foo_bar", "foo__bar", "foo-bar", "foo---bar", "a.b/c__d/e---f0" }) |ok| {
        try t.expect(validRepoSegment(ok) or mem.findScalar(u8, ok, '/') != null);
    }
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Bytes{ "a/b.c", "a/b_c", "a/b__c", "a/b-c", "a/b---c", "example.org/a.b/c__d" }) |ref| {
        _ = try Reference.parse(arena.allocator(), ref);
    }
    for ([_]Bytes{ "example.org/a..b", "example.org/a___b", "example.org/a._b", "example.org/a-.b", "example.org/a_-b", "example.org/Upper", "example.org/a/.b", "example.org/a/b-" }) |bad| {
        try t.expectError(error.InvalidRepository, Reference.parse(arena.allocator(), bad));
    }
}

test "quoted bearer challenge commas and explicit mount multi-scope" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const parsed = try parseBearerChallenge(arena.allocator(), "Bearer scope=\"repository:a/b:pull,push repository:c/d:pull\",realm=\"https://auth.example.com/tok\",service=\"s\"");
    try t.expectEqualStrings("https://auth.example.com/tok", parsed.realm);
    try t.expectEqualStrings("s", parsed.service);
    try t.expectEqualStrings("repository:a/b:pull,push repository:c/d:pull", parsed.scope.?);
    const url = try tokenScope(arena.allocator(), "Bearer scope=\"repository:other:push,pull\",realm=\"https://auth.example.com/tok\",service=\"s\"", "team/dst", .push, "team/src");
    try t.expectEqualStrings("https://auth.example.com/tok?service=s&scope=repository:team/dst:pull,push&scope=repository:team/src:pull", url);
}

test "referrersTag matches OCI Distribution spec vectors" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings(
        "sha256-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        try referrersTag(a, "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
    );
    try t.expectEqualStrings(
        "sha512-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        try referrersTag(a, "sha512:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
    );
    try t.expectEqualStrings(
        "test-algorithm-using-algorithm-s-alsoSome-InTheEncodedSectionToShowHyphenReplacementAndLotsAndLot",
        try referrersTag(a, "test+algorithm+using+algorithm+separators+and+lots+of+characters+to+excercise+overall+truncation:alsoSome=InTheEncodedSectionToShowHyphenReplacementAndLotsAndLotsOfCharactersToExcerciseEncodedTruncation"),
    );
    try t.expectError(error.InvalidDigest, referrersTag(a, "no-colon"));
}
