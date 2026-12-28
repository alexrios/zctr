const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Digest = [71]u8;
pub const Content = @This();

size: usize,
digest: Digest,

pub fn validate(digest: []const u8) !void {
    if (!std.mem.startsWith(u8, digest, "sha256:") or !validKey(digest[7..])) return error.InvalidDigest;
}

pub fn validKey(key: []const u8) bool {
    if (key.len != 64) return false;
    for (key) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}

fn formatHash(bytes: [32]u8) Digest {
    return "sha256:".* ++ std.fmt.bytesToHex(bytes, .lower);
}

pub fn hash(bytes: []const u8) Digest {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return formatHash(digest);
}

pub fn check(self: Content, digest: []const u8, size: ?usize) !void {
    if (size) |n| if (n != self.size) return error.SizeMismatch;
    if (!std.mem.eql(u8, &self.digest, digest)) return error.DigestMismatch;
}

/// Hashes the stream and optionally saves it, with bounded memory and disk use.
pub fn copy(io: std.Io, reader: *std.Io.Reader, dest: ?std.Io.File, limit: usize) !Content {
    return resumeCopy(io, reader, dest, limit, 0);
}

pub fn resumeCopy(io: std.Io, reader: *std.Io.Reader, dest: ?std.Io.File, limit: usize, prefix: usize) !Content {
    var buf: [64 * 1024]u8 = undefined;
    var sha = Sha256.init(.{});
    var size: usize = 0;
    if (prefix > limit) return error.ContentTooLarge;
    while (size < prefix) {
        const slice = buf[0..@min(prefix - size, buf.len)];
        if (try dest.?.readPositionalAll(io, slice, size) != slice.len) return error.SizeMismatch;
        sha.update(slice);
        size += slice.len;
    }
    while (true) {
        const n = try reader.readSliceShort(&buf);
        if (n > limit - size) return error.ContentTooLarge;
        sha.update(buf[0..n]);
        if (dest) |file| try file.writePositionalAll(io, buf[0..n], size);
        size += n;
        if (n < buf.len) break;
    }
    return .{ .size = size, .digest = formatHash(sha.finalResult()) };
}
