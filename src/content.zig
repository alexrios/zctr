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

/// Computes the OCI Image Spec ChainID for a non-empty ordered list of DiffIDs:
/// ChainID(L0) = L0, ChainID(L0..Ln) = sha256(ChainID(L0..Ln-1) + " " + Ln).
pub fn chainId(arena: std.mem.Allocator, diff_ids: []const []const u8) ![]const u8 {
    if (diff_ids.len == 0) return error.EmptyDiffIds;
    try validate(diff_ids[0]);
    var acc: []const u8 = try arena.dupe(u8, diff_ids[0]);
    for (diff_ids[1..]) |d| {
        try validate(d);
        var sha = Sha256.init(.{});
        sha.update(acc);
        sha.update(" ");
        sha.update(d);
        const next = formatHash(sha.finalResult());
        acc = try arena.dupe(u8, &next);
    }
    return acc;
}

test "chainId matches OCI Image Spec formula" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const l0 = hash("layer-0");
    const l1 = hash("layer-1");
    const single = try chainId(arena, &.{&l0});
    try std.testing.expectEqualStrings(&l0, single);

    const combined = try chainId(arena, &.{ &l0, &l1 });
    var sha = Sha256.init(.{});
    sha.update(&l0);
    sha.update(" ");
    sha.update(&l1);
    const expected = formatHash(sha.finalResult());
    try std.testing.expectEqualStrings(&expected, combined);

    try std.testing.expectError(error.EmptyDiffIds, chainId(arena, &.{}));
    try std.testing.expectError(error.InvalidDigest, chainId(arena, &.{"not-a-digest"}));
}
