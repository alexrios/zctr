const std = @import("std");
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
            if (part.len == 0 or !ascii.isAlphanumeric(part[0]) or !ascii.isAlphanumeric(part[part.len - 1]))
                return error.InvalidRepository;
            for (part) |c| if (!ascii.isLower(c) and !ascii.isDigit(c) and c != '_' and c != '-' and c != '.') return error.InvalidRepository;
        }
        return .{ .host = host, .repository = name, .selector = selector };
    }
};

const accept = "application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, " ++
    "application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json";

pub const Client = struct {
    arena: Allocator,
    http: std.http.Client,
    ref: Reference,
    authorization: ?Bytes = null,

    pub const Kind = enum { manifests, blobs };
    pub const Result = struct { data: Bytes, content: Content };

    pub fn get(self: *Client, kind: Kind, key: Bytes, file: ?std.Io.File, limit: usize) !Result {
        const url = try self.arena.print("https://{s}/v2/{s}/{t}/{s}", .{ self.ref.host, self.ref.repository, kind, key });
        var uri = try std.Uri.parse(url);
        var challenged = false;
        var redirects: usize = 0;
        while (true) {
            try requireHttps(uri);
            const auth = if (redirects == 0) self.authorization else null;
            var req = try self.http.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .authorization = if (auth) |v| .{ .override = v } else .omit,
                    .accept_encoding = .omit,
                },
                .extra_headers = if (kind == .manifests) &.{.{ .name = "Accept", .value = accept }} else &.{},
            });
            defer req.deinit();
            try req.sendBodiless();
            var response = try req.receiveHead(&.{});
            const head = response.head;
            switch (head.status) {
                .ok => {},
                .unauthorized => {
                    if (challenged or redirects != 0) return error.RegistryUnauthorized;
                    const challenge = header(head, "www-authenticate") orelse return error.MissingAuthChallenge;
                    self.authorization = try self.bearer(challenge);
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
            var transfer: [8192]u8 = undefined;
            const body = response.reader(&transfer);
            var data: Bytes = "";
            const content = if (file) |dest| try Content.copy(self.http.io, body, dest, limit) else blk: {
                data = try body.allocRemaining(self.arena, .limited(limit));
                break :blk Content{ .size = data.len, .digest = Content.hash(data) };
            };
            if (expected) |digest| try content.check(digest, null);
            return .{ .data = data, .content = content };
        }
    }

    fn bearer(self: *Client, challenge: Bytes) !Bytes {
        const url = try tokenUrl(self.arena, challenge, self.ref.repository);
        const uri = try std.Uri.parse(url);
        try requireHttps(uri);
        var req = try self.http.request(.GET, uri, .{ .redirect_behavior = .not_allowed, .headers = .{ .accept_encoding = .omit } });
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

fn tokenUrl(arena: Allocator, challenge: Bytes, repository: Bytes) !Bytes {
    if (!ascii.startsWithIgnoreCase(challenge, "Bearer ")) return error.UnsupportedRegistryAuth;
    var realm: ?Bytes = null;
    var service: Bytes = "";
    var params = mem.splitScalar(u8, challenge[7..], ',');
    while (params.next()) |param| {
        const key, const raw = mem.cutScalar(u8, mem.trim(u8, param, " \t"), '=') orelse continue;
        const value = mem.trim(u8, raw, " \t\"");
        if (ascii.eqlIgnoreCase(key, "realm")) realm = value;
        if (ascii.eqlIgnoreCase(key, "service")) service = value;
    }
    const endpoint = realm orelse return error.MissingTokenRealm;
    const sep: u8 = if (mem.findScalar(u8, endpoint, '?') == null) '?' else '&';
    const component = std.Uri.Component{ .raw = service };
    return arena.print("{s}{c}service={f}&scope=repository:{s}:pull", .{
        endpoint, sep, std.fmt.alt(component, .formatEscaped), repository,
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
    const url = try tokenUrl(t.allocator, "Bearer realm=\"https://auth.example.org/token\", service=\"a&b\",scope=\"repository:other:push,pull\"", "library/alpine");
    defer t.allocator.free(url);
    try t.expectEqualStrings("https://auth.example.org/token?service=a%26b&scope=repository:library/alpine:pull", url);
    try t.expectError(error.HttpsRequired, requireHttps(try std.Uri.parse("http://example.org/layer")));
    try t.expectError(error.HttpsRequired, requireHttps(try std.Uri.parse("https://user@example.org/layer")));
}
