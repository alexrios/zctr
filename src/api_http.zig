//! Bounded HTTP/1.1 protocol helpers for the on-demand Docker Engine Unix
//! socket API (`zctr api serve`). Enforces SO_PEERCRED UID matching and strict
//! header/body limits so untrusted clients cannot exhaust memory or descriptors.
const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;
const Io = std.Io;
const Bytes = []const u8;

pub const api_version: Bytes = "1.47";
pub const min_api_version: Bytes = "1.24";
pub const max_header_bytes: usize = 32 * 1024;
pub const max_json_body_bytes: usize = 4 * 1024 * 1024;
pub const max_stream_body_bytes: usize = 512 * 1024 * 1024;

pub const Header = struct { name: Bytes, value: Bytes };

pub const Request = struct {
    method: Bytes,
    raw_target: Bytes,
    path: Bytes,
    query: Bytes,
    headers: []const Header,
    content_length: ?usize,
    chunked: bool,
    keep_alive: bool,
    buffered: Bytes,

    pub fn header(self: Request, name: Bytes) ?Bytes {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn param(self: Request, arena: mem.Allocator, key: Bytes) !?Bytes {
        var it = mem.splitScalar(u8, self.query, '&');
        while (it.next()) |part| {
            if (part.len == 0) continue;
            const kv = mem.cutScalar(u8, part, '=');
            const raw_k = if (kv) |p| p[0] else part;
            if (!mem.eql(u8, try percentDecode(arena, raw_k), key)) continue;
            return try percentDecode(arena, if (kv) |p| p[1] else "");
        }
        return null;
    }

    pub fn paramBool(self: Request, arena: mem.Allocator, key: Bytes) !bool {
        const v = try self.param(arena, key) orelse return false;
        return mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true") or
            std.ascii.eqlIgnoreCase(v, "yes");
    }
};

pub fn stripVersionPrefix(path: Bytes) Bytes {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] == '/');
    if (mem.startsWith(u8, path, "/v1.")) {
        var i: usize = 4;
        while (i < path.len and std.ascii.isDigit(path[i])) : (i += 1) {}
        if (i > 4 and i < path.len and path[i] == '/') return path[i..];
        if (i > 4 and i == path.len) return "/";
    }
    return path;
}

fn containsIgnoreCase(haystack: Bytes, needle: Bytes) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn percentDecode(arena: mem.Allocator, raw: Bytes) !Bytes {
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '+') {
            try out.append(arena, ' ');
        } else if (c == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return error.InvalidEncoding;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return error.InvalidEncoding;
            try out.append(arena, (hi << 4) | lo);
            i += 2;
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

pub fn parseRequestHead(arena: mem.Allocator, raw: Bytes) !Request {
    std.debug.assert(raw.len > 0);
    std.debug.assert(raw.len <= max_header_bytes);
    const sep = mem.find(u8, raw, "\r\n\r\n") orelse return error.IncompleteHeaders;
    const head = raw[0..sep];
    const rest = raw[sep + 4 ..];
    var lines = mem.splitSequence(u8, head, "\r\n");
    const req_line = lines.next() orelse return error.BadRequest;
    var parts = mem.tokenizeScalar(u8, req_line, ' ');
    const method = parts.next() orelse return error.BadRequest;
    const raw_target = parts.next() orelse return error.BadRequest;
    const version = parts.next() orelse return error.BadRequest;
    if (parts.next() != null) return error.BadRequest;
    if (!mem.eql(u8, version, "HTTP/1.1") and !mem.eql(u8, version, "HTTP/1.0")) {
        return error.BadRequest;
    }
    const split = mem.cutScalar(u8, raw_target, '?');
    const path_raw = if (split) |s| s[0] else raw_target;
    const query = if (split) |s| s[1] else "";
    if (path_raw.len == 0 or path_raw[0] != '/') return error.BadRequest;
    const path = stripVersionPrefix(try percentDecode(arena, path_raw));

    var headers = std.ArrayList(Header).empty;
    var content_length: ?usize = null;
    var chunked = false;
    var keep_alive = mem.eql(u8, version, "HTTP/1.1");
    while (lines.next()) |line| {
        if (headers.items.len >= 128) return error.HeadersTooLarge;
        const kv = mem.cutScalar(u8, line, ':') orelse return error.BadRequest;
        const name = mem.trim(u8, kv[0], " \t");
        const val = mem.trim(u8, kv[1], " \t");
        if (name.len == 0) return error.BadRequest;
        try headers.append(arena, .{ .name = name, .value = val });
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, val, 10) catch return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (containsIgnoreCase(val, "chunked")) chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (containsIgnoreCase(val, "close")) {
                keep_alive = false;
            } else if (containsIgnoreCase(val, "keep-alive")) {
                keep_alive = true;
            }
        }
    }
    return .{
        .method = method,
        .raw_target = raw_target,
        .path = path,
        .query = query,
        .headers = headers.items,
        .content_length = content_length,
        .chunked = chunked,
        .keep_alive = keep_alive,
        .buffered = rest,
    };
}

pub fn verifyPeerUid(fd: linux.fd_t) !void {
    const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Ucred = .{ .pid = 0, .uid = std.math.maxInt(u32), .gid = 0 };
    var len: linux.socklen_t = @sizeOf(Ucred);
    const rc = linux.getsockopt(
        fd,
        linux.SOL.SOCKET,
        linux.SO.PEERCRED,
        @ptrCast(&cred),
        &len,
    );
    if (linux.errno(rc) != .SUCCESS or len != @sizeOf(Ucred)) return error.PeerAuthFailed;
    if (cred.uid != linux.getuid()) return error.PeerForbidden;
}

pub fn readRequestHead(arena: mem.Allocator, fd: linux.fd_t) !?Request {
    var buf = try arena.alloc(u8, max_header_bytes);
    var used: usize = 0;
    while (used < max_header_bytes) {
        const rc = linux.read(fd, buf[used..].ptr, max_header_bytes - used);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    if (used == 0) return null;
                    return error.IncompleteHeaders;
                }
                used += rc;
                if (mem.find(u8, buf[0..used], "\r\n\r\n") != null) {
                    return try parseRequestHead(arena, buf[0..used]);
                }
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    return error.HeadersTooLarge;
}

fn readSome(fd: linux.fd_t, buf: []u8) !usize {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

const Reader = struct {
    fd: linux.fd_t,
    buf: Bytes,
    pos: usize = 0,
    scratch: [8192]u8 = undefined,

    fn byte(self: *Reader) !u8 {
        if (self.pos < self.buf.len) {
            const c = self.buf[self.pos];
            self.pos += 1;
            return c;
        }
        const n = try readSome(self.fd, &self.scratch);
        if (n == 0) return error.UnexpectedEof;
        self.buf = self.scratch[0..n];
        self.pos = 1;
        return self.scratch[0];
    }

    fn readSlice(self: *Reader, out: []u8) !usize {
        if (self.pos < self.buf.len) {
            const avail = self.buf.len - self.pos;
            const take = @min(avail, out.len);
            @memcpy(out[0..take], self.buf[self.pos .. self.pos + take]);
            self.pos += take;
            return take;
        }
        return readSome(self.fd, out);
    }

    fn line(self: *Reader, out: []u8) !Bytes {
        var len: usize = 0;
        while (len < out.len) {
            const c = try self.byte();
            if (c == '\n') {
                if (len > 0 and out[len - 1] == '\r') return out[0 .. len - 1];
                return out[0..len];
            }
            out[len] = c;
            len += 1;
        }
        return error.BadChunkHeader;
    }
};

pub fn streamBodyToFile(
    io: Io,
    fd: linux.fd_t,
    req: Request,
    file: Io.File,
    limit: usize,
) !usize {
    var r = Reader{ .fd = fd, .buf = req.buffered };
    var chunk: [32768]u8 = undefined;
    var total: usize = 0;
    if (req.chunked) {
        var hdr: [128]u8 = undefined;
        while (true) {
            const raw_len = try r.line(&hdr);
            const semi = mem.cutScalar(u8, raw_len, ';');
            const hex = mem.trim(u8, if (semi) |s| s[0] else raw_len, " \t");
            const size = std.fmt.parseInt(usize, hex, 16) catch return error.BadChunkHeader;
            if (size == 0) {
                while ((try r.line(&hdr)).len != 0) {}
                break;
            }
            if (total +| size > limit) return error.BodyTooLarge;
            var rem = size;
            while (rem > 0) {
                const n = try r.readSlice(chunk[0..@min(rem, chunk.len)]);
                if (n == 0) return error.UnexpectedEof;
                try file.writeStreamingAll(io, chunk[0..n]);
                total += n;
                rem -= n;
            }
            if ((try r.line(&hdr)).len != 0) return error.BadChunkHeader;
        }
        return total;
    }
    const expected = req.content_length orelse return 0;
    if (expected > limit) return error.BodyTooLarge;
    var rem = expected;
    while (rem > 0) {
        const n = try r.readSlice(chunk[0..@min(rem, chunk.len)]);
        if (n == 0) return error.UnexpectedEof;
        try file.writeStreamingAll(io, chunk[0..n]);
        total += n;
        rem -= n;
    }
    return total;
}

pub fn readBodyAlloc(arena: mem.Allocator, fd: linux.fd_t, req: Request, limit: usize) ![]u8 {
    std.debug.assert(limit <= max_json_body_bytes);
    var r = Reader{ .fd = fd, .buf = req.buffered };
    var out = std.ArrayList(u8).empty;
    var chunk: [16384]u8 = undefined;
    if (req.chunked) {
        var hdr: [128]u8 = undefined;
        while (true) {
            const raw_len = try r.line(&hdr);
            const semi = mem.cutScalar(u8, raw_len, ';');
            const hex = mem.trim(u8, if (semi) |s| s[0] else raw_len, " \t");
            const size = std.fmt.parseInt(usize, hex, 16) catch return error.BadChunkHeader;
            if (size == 0) {
                while ((try r.line(&hdr)).len != 0) {}
                break;
            }
            if (out.items.len +| size > limit) return error.BodyTooLarge;
            var rem = size;
            while (rem > 0) {
                const n = try r.readSlice(chunk[0..@min(rem, chunk.len)]);
                if (n == 0) return error.UnexpectedEof;
                try out.appendSlice(arena, chunk[0..n]);
                rem -= n;
            }
            if ((try r.line(&hdr)).len != 0) return error.BadChunkHeader;
        }
        return out.items;
    }
    const expected = req.content_length orelse return try arena.alloc(u8, 0);
    if (expected > limit) return error.BodyTooLarge;
    var rem = expected;
    while (rem > 0) {
        const n = try r.readSlice(chunk[0..@min(rem, chunk.len)]);
        if (n == 0) return error.UnexpectedEof;
        try out.appendSlice(arena, chunk[0..n]);
        rem -= n;
    }
    return out.items;
}

pub fn writeAll(fd: linux.fd_t, data: Bytes) !void {
    var pos: usize = 0;
    while (pos < data.len) {
        const rc = linux.sendto(fd, data[pos..].ptr, data.len - pos, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                pos += rc;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn statusText(code: u16) Bytes {
    return switch (code) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        304 => "Not Modified",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        else => "Status",
    };
}

pub fn send(
    arena: mem.Allocator,
    fd: linux.fd_t,
    status: u16,
    content_type: Bytes,
    body: Bytes,
    head_only: bool,
) !void {
    std.debug.assert(status >= 100);
    std.debug.assert(status < 600);
    const hdr = try arena.print(
        "HTTP/1.1 {d} {s}\r\n" ++
            "API-Version: {s}\r\n" ++
            "OSType: linux\r\n" ++
            "Docker-Experimental: true\r\n" ++
            "Content-Type: {s}\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n\r\n",
        .{ status, statusText(status), api_version, content_type, body.len },
    );
    try writeAll(fd, hdr);
    if (!head_only and body.len > 0) try writeAll(fd, body);
}

pub fn sendJson(arena: mem.Allocator, fd: linux.fd_t, status: u16, value: anytype) !void {
    const body = try std.json.Stringify.valueAlloc(arena, value, .{});
    return send(arena, fd, status, "application/json", body, false);
}

pub fn sendError(arena: mem.Allocator, fd: linux.fd_t, status: u16, message: Bytes) !void {
    return sendJson(arena, fd, status, .{ .message = message });
}

pub fn frameLog(arena: mem.Allocator, stream_id: u8, payload: Bytes) !Bytes {
    std.debug.assert(stream_id == 1 or stream_id == 2);
    if (payload.len == 0) return "";
    const frame = try arena.alloc(u8, 8 + payload.len);
    frame[0] = stream_id;
    frame[1] = 0;
    frame[2] = 0;
    frame[3] = 0;
    mem.writeInt(u32, frame[4..8], @intCast(payload.len), .big);
    @memcpy(frame[8..], payload);
    return frame;
}

test "api_http parses version prefix, query params, chunked headers and log frames" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/containers/json", stripVersionPrefix("/v1.47/containers/json"));
    try std.testing.expectEqualStrings("/_ping", stripVersionPrefix("/v1.24/_ping"));
    try std.testing.expectEqualStrings("/_ping", stripVersionPrefix("/_ping"));
    try std.testing.expectEqualStrings("/", stripVersionPrefix("/v1.45"));

    const raw =
        "POST /v1.45/containers/create?name=my%20app&rm=1 HTTP/1.1\r\n" ++
        "Host: localhost\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "Connection: close\r\n\r\n" ++
        "4\r\ntest\r\n0\r\n\r\n";
    const req = try parseRequestHead(arena, raw);
    try std.testing.expectEqualStrings("POST", req.method);
    try std.testing.expectEqualStrings("/containers/create", req.path);
    try std.testing.expectEqualStrings("my app", (try req.param(arena, "name")).?);
    try std.testing.expect(try req.paramBool(arena, "rm"));
    try std.testing.expect(req.chunked and !req.keep_alive);
    try std.testing.expectEqualStrings("localhost", req.header("host").?);

    const frame = try frameLog(arena, 1, "hi\n");
    try std.testing.expectEqual(@as(usize, 11), frame.len);
    try std.testing.expectEqual(@as(u8, 1), frame[0]);
    try std.testing.expectEqual(@as(u32, 3), mem.readInt(u32, frame[4..8], .big));
    try std.testing.expectEqualStrings("hi\n", frame[8..]);
}
