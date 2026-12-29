//! Detached OpenPGP (GPG) signing and isolated-keyring verification.
//! Verification runs in a disposable 0700 GNUPGHOME and never touches ~/.gnupg.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Bytes = []const u8;
const files = @import("files.zig");

pub fn signDetached(init: std.process.Init, key_id: Bytes, homedir: ?Bytes, payload: Bytes) !Bytes {
    const arena = init.arena.allocator();
    const io = init.io;
    const rt = try files.base(init, .runtime);
    const tmp_root = try files.private(io, .cwd(), rt);
    defer tmp_root.close(io);
    const name = try arena.print("gpg-sign-{s}", .{try files.nonce(init)});
    const dir = try files.private(io, tmp_root, name);
    defer {
        dir.close(io);
        tmp_root.deleteTree(io, name) catch {};
    }
    const dir_path = try dir.realPathFileAlloc(io, ".", arena);
    const in_path = try std.fs.path.join(arena, &.{ dir_path, "payload.json" });
    const out_path = try std.fs.path.join(arena, &.{ dir_path, "sig.asc" });
    try files.atomic(io, dir, "payload.json", payload);
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.append(arena, "gpg");
    if (homedir) |h| {
        const hd = try Dir.cwd().realPathFileAlloc(io, h, arena);
        try argv.appendSlice(arena, &.{ "--homedir", hd });
    }
    try argv.appendSlice(arena, &.{ "--batch", "--yes", "--armor", "--detach-sign", "-u", key_id, "-o", out_path, in_path });
    const res = std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(8192),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.GpgUnavailable,
        else => return err,
    };
    if (!res.term.success()) return error.GpgSigningFailed;
    return files.readRegular(init, dir, "sig.asc", 65536);
}

pub fn verifyDetached(
    init: std.process.Init,
    keyring_path: ?Bytes,
    key_data: ?Bytes,
    expected_id: ?Bytes,
    payload: Bytes,
    sig_asc: Bytes,
) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const rt = try files.base(init, .runtime);
    const tmp_root = try files.private(io, .cwd(), rt);
    defer tmp_root.close(io);
    const name = try arena.print("gpg-verify-{s}", .{try files.nonce(init)});
    const dir = try files.private(io, tmp_root, name);
    defer {
        dir.close(io);
        tmp_root.deleteTree(io, name) catch {};
    }
    const dir_path = try dir.realPathFileAlloc(io, ".", arena);
    const home_path = try std.fs.path.join(arena, &.{ dir_path, "gnupg" });
    const home_dir = try files.private(io, dir, "gnupg");
    home_dir.close(io);

    const key_bytes = if (keyring_path) |kp|
        try files.readRegular(init, .cwd(), kp, 4 * 1024 * 1024)
    else if (key_data) |kd|
        kd
    else
        return error.MissingGpgKeyring;
    try files.atomic(io, dir, "pub.key", key_bytes);
    const key_file_path = try std.fs.path.join(arena, &.{ dir_path, "pub.key" });

    const imp = std.process.run(arena, io, .{
        .argv = &.{ "gpg", "--homedir", home_path, "--batch", "--quiet", "--import", key_file_path },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(8192),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.GpgUnavailable,
        else => return err,
    };
    if (!imp.term.success()) return error.InvalidGpgKeyring;

    try files.atomic(io, dir, "payload.json", payload);
    try files.atomic(io, dir, "sig.asc", sig_asc);
    const in_path = try std.fs.path.join(arena, &.{ dir_path, "payload.json" });
    const sig_path = try std.fs.path.join(arena, &.{ dir_path, "sig.asc" });

    const ver = std.process.run(arena, io, .{
        .argv = &.{ "gpg", "--homedir", home_path, "--batch", "--status-fd", "1", "--verify", sig_path, in_path },
        .stdout_limit = .limited(16384),
        .stderr_limit = .limited(8192),
    }) catch |err| switch (err) {
        error.FileNotFound => return error.GpgUnavailable,
        else => return err,
    };
    if (!ver.term.success()) return error.InvalidImageSignature;

    var validsig_fpr: ?Bytes = null;
    var lines = mem.tokenizeAny(u8, ver.stdout, "\r\n");
    while (lines.next()) |line| {
        if (mem.cutPrefix(u8, line, "[GNUPG:] VALIDSIG ")) |rest| {
            var cols = mem.tokenizeScalar(u8, rest, ' ');
            validsig_fpr = cols.next();
            break;
        }
    }
    const fpr = validsig_fpr orelse return error.InvalidImageSignature;
    if (expected_id) |want| {
        if (want.len == 0 or want.len > fpr.len or !std.ascii.eqlIgnoreCase(fpr[fpr.len - want.len ..], want)) {
            return error.GpgIdentityMismatch;
        }
    }
}
