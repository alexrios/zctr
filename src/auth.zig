//! Only credentials explicitly stored for the registry are eligible for use.
//! Helpers exchange Docker credential protocol messages via stdin/stdout.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Bytes = []const u8;
const files = @import("files.zig");
const Content = @import("content.zig");
const registry = @import("registry.zig");
const Options = @import("options.zig");
const eq = Options.eq;

pub const Config = struct {
    host: Bytes,
    http: bool = false,
    helper: ?Bytes = null,
    token_host: ?Bytes = null,

    pub fn scheme(self: Config) Bytes {
        return if (self.http) "http" else "https";
    }

    pub fn url(self: Config, arena: mem.Allocator) !Bytes {
        return arena.print("{s}://{s}", .{ self.scheme(), self.host });
    }

    pub fn matches(self: Config, arena: mem.Allocator, uri: std.Uri) !bool {
        if (uri.user != null or uri.password != null or uri.host == null or !std.ascii.eqlIgnoreCase(uri.scheme, self.scheme())) return false;
        const origin = try std.Uri.parse(try self.url(arena));
        const port: u16 = if (self.http) 80 else 443;
        return (origin.port orelse port) == (uri.port orelse port) and std.ascii.eqlIgnoreCase(try uri.host.?.toRawMaybeAlloc(arena), try origin.host.?.toRawMaybeAlloc(arena));
    }
};

const Secret = struct {
    Username: Bytes,
    Secret: Bytes,

    fn validate(self: Secret) !void {
        if (self.Username.len == 0 or self.Username.len > 256 or mem.findAny(u8, self.Username, ":\x00\r\n") != null or
            self.Secret.len == 0 or self.Secret.len > 8192 or mem.findAny(u8, self.Secret, "\x00\r\n") != null) return error.InvalidRegistryCredentials;
    }

    fn header(self: Secret, arena: mem.Allocator) !Bytes {
        try self.validate();
        const plain = try arena.print("{s}:{s}", .{ self.Username, self.Secret });
        const enc = std.base64.standard.Encoder;
        const data = try arena.alloc(u8, enc.calcSize(plain.len));
        return arena.print("Basic {s}", .{enc.encode(data, plain)});
    }
};

pub fn config(init: std.process.Init, host: Bytes) !Config {
    const path = try files.base(init, .config);
    const dir = Io.Dir.cwd().openDir(init.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .host = host },
        else => return err,
    };
    defer dir.close(init.io);
    try files.checkPrivate(dir);
    const entries = files.read(init, dir, "registries.json", []const Config) catch |err| switch (err) {
        error.FileNotFound => return .{ .host = host },
        else => return error.InvalidRegistryConfig,
    };
    var selected: ?Config = null;
    for (entries) |entry| {
        if (!eq(entry.host, host)) continue;
        if (selected != null) return error.DuplicateRegistry;
        if (entry.http and !mem.startsWith(u8, host, "127.0.0.1:")) return error.HttpRequiresLoopback;
        if (entry.helper) |h| {
            if (h.len == 0 or h.len > 128) return error.InvalidCredentialHelper;
            for (h) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidCredentialHelper;
        }
        selected = entry;
    }
    return selected orelse .{ .host = host };
}

fn helper(init: std.process.Init, cfg: Config, op: Bytes, input: Bytes) !Bytes {
    const io = init.io;
    const arena = init.arena.allocator();
    const program = try arena.print("docker-credential-{s}", .{cfg.helper.?});
    var child = try std.process.spawn(io, .{ .argv = &.{ program, op }, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    defer if (child.id != null) child.kill(io);
    try child.stdin.?.writeStreamingAll(io, input);
    child.stdin.?.close(io);
    child.stdin = null;
    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const data = try reader.interface.allocRemaining(arena, .limited(65536));
    if (!(try child.wait(io)).success()) return error.CredentialHelperFailed;
    return data;
}

fn key(init: std.process.Init, host: Bytes) !Bytes {
    const digest = Content.hash(host);
    return init.arena.allocator().print("auth-{s}.json", .{digest[7..]});
}

pub fn basic(init: std.process.Init, cfg: Config) !?Bytes {
    const arena = init.arena.allocator();
    if (cfg.helper != null) {
        const data = try helper(init, cfg, "get", try cfg.url(arena));
        const result = std.json.parseFromSliceLeaky(Secret, arena, data, .{ .ignore_unknown_fields = true }) catch return error.InvalidHelperResponse;
        return try result.header(arena);
    }
    const dir = Io.Dir.cwd().openDir(init.io, try files.base(init, .config), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(init.io);
    try files.checkPrivate(dir);
    const name = try key(init, cfg.host);
    const stat = @import("tree.zig").stat(dir, name) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.uid != std.os.linux.getuid() or stat.mode & 0o170077 != 0o100000) return error.UnsafeCredentialFile;
    const saved = try files.read(init, dir, name, Secret);
    return try saved.header(arena);
}

pub fn run(init: std.process.Init, args: []const Bytes, login: bool) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var username: ?Bytes = null;
    var pipe = false;
    var name: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--username") orelse try Options.value(args, &i, "-u")) |v| {
            username = v;
        } else if (eq(args[i], "--password-stdin")) {
            pipe = true;
        } else if (name == null and !mem.startsWith(u8, args[i], "-")) {
            name = args[i];
        } else return error.Usage;
    }
    const server = name orelse "docker.io";
    if (mem.findAny(u8, server, "/@") != null) return error.InvalidRegistry;
    const ref = try registry.Reference.parse(arena, try arena.print("{s}/probe", .{server}));
    if (!eq(server, "docker.io") and !eq(ref.host, server)) return error.InvalidRegistry;
    const cfg = try config(init, ref.host);
    const dir = try files.private(io, .cwd(), try files.base(init, .config));
    defer dir.close(io);
    const path = try key(init, cfg.host);
    if (!login) {
        if (pipe or username != null) return error.Usage;
        if (cfg.helper != null) _ = try helper(init, cfg, "erase", try cfg.url(arena));
        dir.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
        return files.stdout(init, "Logged out of {s}\n", .{cfg.host});
    }
    if (username == null or !pipe or try Io.File.stdin().isTty(io)) return error.PipePasswordToStdin;
    var buf: [1024]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buf);
    const data = try reader.interface.allocRemaining(arena, .limited(8194));
    defer std.crypto.secureZero(u8, data);
    const secret = Secret{ .Username = username.?, .Secret = mem.trimEnd(u8, data, "\r\n") };
    var client = registry.Client.init(init, ref, cfg);
    defer client.http.deinit();
    client.credentials = try secret.header(arena);
    try client.ping();
    if (cfg.helper != null) {
        const message = .{ .ServerURL = try cfg.url(arena), .Username = secret.Username, .Secret = secret.Secret };
        _ = try helper(init, cfg, "store", try std.json.Stringify.valueAlloc(arena, message, .{}));
        dir.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
    } else {
        try files.write(init, dir, path, secret);
    }
    return files.stdout(init, "Logged in to {s}\n", .{cfg.host});
}
