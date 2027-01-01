//! Only a new run or create consumes user defaults. Starting a saved
//! definition, building an image and executing a command are reproducible
//! even after the user's configuration changes.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const linux = std.os.linux;
const files = @import("files.zig");
const Log = @import("logs.zig");
const Bytes = []const u8;
const Config = @This();

pub const Userns = enum { auto, single, private, @"keep-id" };

pull: @import("image.zig").Policy = .missing,
network: enum { pasta, none } = .pasta,
userns: Userns = .auto,
env: []const Bytes = &.{},
workdir: ?Bytes = null,
hostname: ?Bytes = null,
stop_timeout: u16 = 3,
log_max_size: ?Bytes = null,
log_max_files: ?u8 = null,

pub fn path(init: std.process.Init, selected: ?Bytes) !Bytes {
    if (selected orelse init.environ_map.get("ZCTR_CONFIG")) |file| {
        if (file.len == 0) return error.InvalidConfigPath;
        return file;
    }
    return std.fs.path.join(init.arena.allocator(), &.{ try files.base(init, .config), "config.json" });
}

pub fn load(init: std.process.Init, selected: ?Bytes) !Config {
    const name = try path(init, selected);
    const fd = std.posix.openat(Io.Dir.cwd().handle, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch |err| switch (err) {
        error.FileNotFound => if (selected == null and init.environ_map.get("ZCTR_CONFIG") == null) return .{} else return error.ConfigNotFound,
        else => return err,
    };
    const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(init.io);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .MODE = true, .TYPE = true, .UID = true, .SIZE = true }, &st)) != .SUCCESS or
        !st.mask.MODE or !st.mask.TYPE or !st.mask.UID or !st.mask.SIZE or st.mode & 0o170022 != 0o100000 or st.uid != linux.getuid()) return error.UnsafeConfig;
    if (st.size > 128 * 1024) return error.ConfigTooLarge;
    const arena = init.arena.allocator();
    const data = try arena.alloc(u8, @intCast(st.size));
    if (try file.readPositionalAll(init.io, data, 0) != data.len) return error.ConfigChanged;
    const cfg = std.json.parseFromSliceLeaky(Config, arena, data, .{}) catch return error.InvalidConfig;
    if (cfg.hostname) |hostname| {
        if (!@import("containers.zig").validName(hostname) or mem.findScalar(u8, hostname, '_') != null) return error.InvalidHostname;
    }
    if (cfg.workdir) |dir| files.absolute(dir) catch return error.InvalidWorkingDirectory;
    for (cfg.env) |item| {
        const pair = mem.cutScalar(u8, item, '=') orelse return error.InvalidEnvironment;
        if (!@import("buildsyntax.zig").nameValid(pair[0]) or mem.findScalar(u8, item, 0) != null) return error.InvalidEnvironment;
    }
    if (try cfg.logging()) |log| try log.validate();
    return cfg;
}

pub fn logging(self: Config) !?Log.Config {
    if (self.log_max_size == null and self.log_max_files == null) return null;
    var result = Log.Config{};
    if (self.log_max_size) |size| result.size = try Log.Config.parseSize(size);
    if (self.log_max_files) |count| result.files = count;
    return result;
}

pub fn run(init: std.process.Init, selected: ?Bytes, args: []const Bytes) !u8 {
    const eq = @import("options.zig").eq;
    if (args.len == 1 and eq(args[0], "path")) return files.stdout(init, "{s}\n", .{try path(init, selected)});
    if (args.len == 0 or !eq(args[0], "show") or args.len > 2 or (args.len == 2 and !eq(args[1], "--json"))) return error.Usage;
    var cfg = try load(init, selected);
    const arena = init.arena.allocator();
    const env = try arena.alloc(Bytes, cfg.env.len);
    for (env, cfg.env) |*item, pair| item.* = try arena.print("{s}=<redacted>", .{mem.cutScalar(u8, pair, '=').?[0]});
    cfg.env = env;
    return files.json(init, cfg);
}
