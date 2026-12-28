//! Parse the supported Compose subset up front. Reject unknown settings
//! and cyclic dependencies before creating or removing project resources.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Value = std.json.Value;
const Bytes = []const u8;
const List = std.ArrayList(Bytes);
const Map = std.json.ObjectMap;
const syntax = @import("buildsyntax.zig");
const Runtime = @import("containers.zig");
const Env = @import("interpolate.zig");
const files = @import("files.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const Project = @This();

pub const Condition = enum { service_started, service_healthy, service_completed_successfully };
pub const Dependency = struct { service: Bytes, condition: Condition = .service_started };
pub const Service = struct {
    name: Bytes,
    options: Options,
    build: ?[]const Bytes,
    force_build: bool = false,
    explicit_image: bool,
    needs: []const Dependency,
};
pub const Network = struct { name: Bytes, internal: bool = false };

init: std.process.Init,
arena: mem.Allocator,
path: Bytes,
name: Bytes,
owner: Bytes,
doc: Value,
env: Env,
volumes: std.StringArrayHashMapUnmanaged(Bytes) = .empty,
networks: std.StringArrayHashMapUnmanaged(Network) = .empty,
services: std.StringArrayHashMapUnmanaged(Service) = .empty,
order: []const Bytes = &.{},

fn string(v: Value) !Bytes {
    if (v != .string) return error.ExpectedComposeString;
    return v.string;
}

fn boolean(v: Value) !bool {
    const s = try string(v);
    if (std.ascii.eqlIgnoreCase(s, "true")) return true;
    if (std.ascii.eqlIgnoreCase(s, "false")) return false;
    return error.ExpectedComposeBoolean;
}

fn array(v: Value) ![]const Value {
    if (v != .array) return error.ExpectedComposeList;
    return v.array.items;
}

fn map(v: Value) !Map {
    if (v != .object) return error.ExpectedComposeMapping;
    return v.object;
}

fn fields(scope: Bytes, v: Value, allowed: Bytes) !Map {
    const m = try map(v);
    for (m.keys()) |key| {
        var valid = mem.tokenizeScalar(u8, allowed, ' ');
        while (valid.next()) |k| {
            if (eq(k, key)) break;
        } else {
            std.debug.print("zctr: unsupported {s} directive {s}\n", .{ scope, if (Runtime.validName(key)) key else "<invalid>" });
            return error.UnsupportedComposeDirective;
        }
    }
    return m;
}

pub fn load(init: std.process.Init, file: ?Bytes, project_name: ?Bytes) !Project {
    const arena = init.arena.allocator();
    const io = init.io;
    const path = if (file) |f| try Dir.cwd().realPathFileAlloc(io, f, arena) else Dir.cwd().realPathFileAlloc(io, "compose.yaml", arena) catch |err| switch (err) {
        error.FileNotFound => Dir.cwd().realPathFileAlloc(io, "compose.yml", arena) catch return error.ComposeFileNotFound,
        else => return err,
    };
    const parent = std.fs.path.dirname(path) orelse return error.InvalidProjectPath;
    const dir = try Dir.cwd().openDir(io, parent, .{ .follow_symlinks = false });
    defer dir.close(io);
    const data = try files.readRegular(init, dir, std.fs.path.basename(path), 2 * 1024 * 1024);
    var doc = try @import("yaml.zig").parse(arena, data);
    var env = Env{ .arena = arena, .host = init.environ_map };
    const dot = files.readRegular(init, dir, ".env", 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    try env.load(dot);
    try env.apply(&doc);
    const keys = try fields("top-level", doc, "name services networks volumes");
    const name = project_name orelse env.get("COMPOSE_PROJECT_NAME") orelse if (keys.get("name")) |n| try string(n) else std.fs.path.basename(parent);
    if (!Runtime.validName(name)) return error.InvalidProjectName;
    const owner = try @import("buildcache.zig").key(arena, .{ .directory = parent, .project = name });
    var self = Project{ .init = init, .arena = arena, .path = parent, .name = name, .owner = owner, .doc = doc, .env = env };
    if (keys.get("volumes")) |declared| {
        const vols = try map(declared);
        for (vols.keys(), vols.values()) |key, v| {
            if (v != .null) _ = try fields("volume", v, "");
            try self.volumes.put(arena, key, try self.scoped(key));
        }
    }
    if (keys.get("networks")) |declared| {
        const nets = try map(declared);
        for (nets.keys(), nets.values()) |key, v| {
            const settings = if (v == .null) Map.empty else try fields("network", v, "internal");
            const internal = if (settings.get("internal")) |flag| try boolean(flag) else false;
            try self.networks.put(arena, key, .{ .name = try self.scoped(key), .internal = internal });
        }
    }
    const services = try map(keys.get("services") orelse return error.MissingServices);
    if (services.count() == 0 or services.count() > 128) return error.InvalidServiceCount;
    for (services.keys(), services.values()) |key, v| {
        if (!Runtime.validName(key)) return error.InvalidServiceName;
        const service = self.parseService(key, v) catch |err| {
            std.debug.print("zctr: invalid service {s}\n", .{key});
            return err;
        };
        for (self.services.values()) |existing| if (eq(existing.options.name.?, service.options.name.?)) return error.DuplicateContainerName;
        try self.services.put(arena, key, service);
    }
    var order: List = .empty;
    var visit: [128]u2 = @splat(0);
    for (self.services.keys()) |key| try self.orderService(&order, &visit, key);
    self.order = order.items;
    return self;
}

fn scoped(self: *Project, key: Bytes) !Bytes {
    const result = try self.arena.print("{s}_{s}", .{ self.name, key });
    if (!Runtime.validName(key) or !Runtime.validName(result)) return error.InvalidProjectResourceName;
    return result;
}

fn orderService(self: *Project, order: *List, visit: *[128]u2, key: Bytes) anyerror!void {
    const index = self.services.getIndex(key) orelse {
        std.debug.print("zctr: undefined dependency {s}\n", .{if (Runtime.validName(key)) key else "<invalid>"});
        return error.UnknownService;
    };
    if (visit[index] == 2) return;
    if (visit[index] == 1) return error.CircularServiceDependency;
    visit[index] = 1;
    for (self.services.values()[index].needs) |dep| try self.orderService(order, visit, dep.service);
    visit[index] = 2;
    try order.append(self.arena, key);
}

fn arguments(self: *Project, v: Value) ![]const Bytes {
    if (v == .string) return syntax.words(self.arena, .empty, try mem.replaceOwned(u8, self.arena, v.string, "$", "$$"));
    const items = try array(v);
    const result = try self.arena.alloc(Bytes, items.len);
    for (items, result) |item, *slot| slot.* = try string(item);
    return result;
}

fn appendVariables(self: *Project, args: *List, v: Value, key: Bytes) !void {
    if (v == .object) {
        for (v.object.keys(), v.object.values()) |name, value| {
            if (!syntax.nameValid(name)) return error.InvalidEnvironment;
            const s = if (value == .null) self.env.get(name) orelse return error.ComposeVariableNotSet else try string(value);
            try args.appendSlice(self.arena, &.{ key, try self.arena.print("{s}={s}", .{ name, s }) });
        }
    } else {
        for (try array(v)) |item| {
            const raw = try string(item);
            const pair = mem.cutScalar(u8, raw, '=');
            const name = if (pair) |p| p[0] else raw;
            if (!syntax.nameValid(name)) return error.InvalidEnvironment;
            const text = if (pair != null) raw else try self.arena.print("{s}={s}", .{ name, self.env.get(name) orelse return error.ComposeVariableNotSet });
            try args.appendSlice(self.arena, &.{ key, text });
        }
    }
}

fn buildArgs(self: *Project, tag: Bytes, v: Value) ![]const Bytes {
    var args: List = .empty;
    try args.appendSlice(self.arena, &.{ "-t", tag });
    const obj = if (v == .string) Map.empty else try fields("build", v, "context dockerfile args target");
    const raw = if (v == .string) v.string else if (obj.get("context")) |value| try string(value) else ".";
    if (mem.find(u8, raw, "://") != null) return error.LocalBuildContextRequired;
    const context = try std.fs.path.resolve(self.arena, &.{ self.path, raw });
    if (obj.get("dockerfile")) |path| try args.appendSlice(self.arena, &.{ "-f", try std.fs.path.resolve(self.arena, &.{ context, try string(path) }) });
    if (obj.get("target")) |target| try args.appendSlice(self.arena, &.{ "--target", try string(target) });
    if (obj.get("args")) |values| try self.appendVariables(&args, values, "--build-arg");
    try args.append(self.arena, context);
    return args.items;
}

fn volume(self: *Project, v: Value) !Bytes {
    if (v == .object) {
        const settings = try fields("mount", v, "type source target read_only");
        const kind = try string(settings.get("type") orelse return error.MissingMountType);
        const src = try string(settings.get("source") orelse return error.MissingMountSource);
        const dest = try string(settings.get("target") orelse return error.MissingMountDestination);
        const readonly = if (settings.get("read_only")) |ro| try boolean(ro) else false;
        const name = if (eq(kind, "volume")) self.volumes.get(src) orelse return error.UndeclaredVolume else if (eq(kind, "bind")) try std.fs.path.resolve(self.arena, &.{ self.path, src }) else return error.InvalidMountType;
        return self.arena.print("{s}:{s}:{s}", .{ name, dest, if (readonly) "ro" else "rw" });
    }
    const raw = try string(v);
    const pair = mem.cutScalar(u8, raw, ':') orelse return raw;
    const src = pair[0];
    const converted = if (mem.startsWith(u8, src, ".") or std.fs.path.isAbsolute(src)) try std.fs.path.resolve(self.arena, &.{ self.path, src }) else self.volumes.get(src) orelse return error.UndeclaredVolume;
    return self.arena.print("{s}:{s}", .{ converted, pair[1] });
}

fn network(self: *Project, args: *List, name: Bytes, key: Bytes, value: Value) !void {
    if (eq(key, "default") and !self.networks.contains(key)) try self.networks.put(self.arena, key, .{ .name = try self.scoped(key) });
    const net = self.networks.get(key) orelse return error.UndeclaredNetwork;
    try args.appendSlice(self.arena, &.{ "--network", net.name, "--network-alias", name });
    if (value != .null) {
        const settings = try fields("network attachment", value, "aliases");
        if (settings.get("aliases")) |aliases| for (try array(aliases)) |item| {
            const alias = try string(item);
            if (!std.ascii.eqlIgnoreCase(alias, name)) try args.appendSlice(self.arena, &.{ "--network-alias", alias });
        };
    }
}

fn depends(self: *Project, v: Value) ![]const Dependency {
    var needs: std.ArrayList(Dependency) = .empty;
    if (v == .object) {
        for (v.object.keys(), v.object.values()) |key, entry| {
            const m = try fields("depends_on", entry, "condition");
            const cond = try string(m.get("condition") orelse return error.MissingDependencyCondition);
            try needs.append(self.arena, .{ .service = key, .condition = std.meta.stringToEnum(Condition, cond) orelse return error.InvalidDependencyCondition });
        }
    } else for (try array(v)) |item| try needs.append(self.arena, .{ .service = try string(item) });
    return needs.items;
}

fn health(self: *Project, v: Value) !@import("policy.zig").Overrides {
    const m = try fields("healthcheck", v, "test disable interval timeout start_period start_interval retries");
    var result = @import("policy.zig").Overrides{};
    if (m.get("disable")) |flag| result.disabled = try boolean(flag);
    if (m.get("test")) |cmd| {
        const test_args = if (cmd == .string) try self.arena.dupe(Bytes, &.{ "CMD-SHELL", cmd.string }) else try self.arguments(cmd);
        if (test_args.len == 1 and eq(test_args[0], "NONE")) result.disabled = true else {
            result.spec.Test = test_args;
            result.custom = true;
        }
    }
    inline for (.{ "interval", "timeout", "start_period", "start_interval", "retries" }, .{ "--health-interval", "--health-timeout", "--health-start-period", "--health-start-interval", "--health-retries" }) |key, flag| {
        if (m.get(key)) |value| {
            var pos: usize = 0;
            _ = try result.parse(self.arena, &.{ flag, try string(value) }, &pos);
        }
    }
    if (result.spec.Test != null or result.disabled) _ = try result.resolve(self.arena, .{});
    return result;
}

fn ulimits(self: *Project, args: *List, v: Value) !void {
    const entries = try map(v);
    for (entries.keys(), entries.values()) |name, spec| {
        const formatted = if (spec == .object) blk: {
            const m = try fields("ulimit", spec, "soft hard");
            const soft = try string(m.get("soft") orelse return error.InvalidUlimit);
            const hard = try string(m.get("hard") orelse return error.InvalidUlimit);
            break :blk try self.arena.print("{s}={s}:{s}", .{ name, soft, hard });
        } else try self.arena.print("{s}={s}", .{ name, try string(spec) });
        try args.appendSlice(self.arena, &.{ "--ulimit", formatted });
    }
}

fn parseService(self: *Project, name: Bytes, v: Value) !Service {
    const settings = try fields("service", v, "image build pull_policy container_name command entrypoint environment env_file working_dir hostname user group_add " ++
        "ports volumes networks network_mode depends_on healthcheck restart read_only cap_add cap_drop " ++
        "mem_limit memswap_limit cpus cpu_shares cpuset pids_limit ulimits stop_signal stop_grace_period tty stdin_open tmpfs");
    const arena = self.arena;
    const container = if (settings.get("container_name")) |n| try string(n) else try arena.print("{s}-{s}-1", .{ self.name, name });
    const tag = if (settings.get("image")) |val| try string(val) else if (settings.contains("build")) try std.ascii.allocLowerString(arena, try arena.print("local/{s}-{s}:latest", .{ self.name, name })) else return error.ServiceImageRequired;
    _ = try @import("registry.zig").Reference.parse(arena, tag);
    var force_build = false;
    var args: List = .empty;
    try args.appendSlice(arena, &.{ "--name", container });
    if (settings.get("pull_policy")) |val| {
        const pol = try string(val);
        if (eq(pol, "build")) {
            if (!settings.contains("build")) return error.BuildDefinitionRequired;
            force_build = true;
            try args.appendSlice(arena, &.{ "--pull", "never" });
        } else if (eq(pol, "missing") or eq(pol, "always") or eq(pol, "never")) {
            try args.appendSlice(arena, &.{ "--pull", pol });
        } else return error.InvalidPullPolicy;
    }
    inline for (.{ "working_dir", "hostname", "user", "restart", "stop_signal", "mem_limit", "memswap_limit", "cpus", "cpu_shares", "cpuset", "pids_limit" }, .{ "--workdir", "--hostname", "--user", "--restart", "--stop-signal", "--memory", "--memory-swap", "--cpus", "--cpu-shares", "--cpuset-cpus", "--pids-limit" }) |key, flag| {
        if (settings.get(key)) |value| try args.appendSlice(arena, &.{ flag, try string(value) });
    }
    inline for (.{ "group_add", "cap_add", "cap_drop" }, .{ "--group-add", "--cap-add", "--cap-drop" }) |key, flag| {
        if (settings.get(key)) |items| for (try array(items)) |item| try args.appendSlice(arena, &.{ flag, try string(item) });
    }
    if (settings.get("ulimits")) |lim| try self.ulimits(&args, lim);
    inline for (.{ "read_only", "tty", "stdin_open" }, .{ "--read-only", "--tty", "--interactive" }) |key, flag| {
        if (settings.get(key)) |value| if (try boolean(value)) try args.append(arena, flag);
    }
    if (settings.get("stop_grace_period")) |val| {
        const ms = try @import("time.zig").durationMs(try string(val));
        if (ms % 1000 != 0) return error.WholeSecondStopTimeoutRequired;
        try args.appendSlice(arena, &.{ "--stop-timeout", try arena.print("{d}", .{ms / 1000}) });
    }
    if (settings.get("env_file")) |val| {
        const items = if (val == .string) try arena.dupe(Value, &.{val}) else try array(val);
        for (items) |item| try args.appendSlice(arena, &.{ "--env-file", try std.fs.path.resolve(arena, &.{ self.path, try string(item) }) });
    }
    if (settings.get("environment")) |val| try self.appendVariables(&args, val, "--env");
    if (settings.get("ports")) |ports| for (try array(ports)) |port| try args.appendSlice(arena, &.{ "--publish", try string(port) });
    if (settings.get("volumes")) |vols| for (try array(vols)) |mount| try args.appendSlice(arena, &.{ "--volume", try self.volume(mount) });
    if (settings.get("tmpfs")) |temp| {
        const items = if (temp == .string) try arena.dupe(Value, &.{temp}) else try array(temp);
        for (items) |item| try args.appendSlice(arena, &.{ "--tmpfs", try string(item) });
    }
    if (settings.get("network_mode")) |mode| {
        if (settings.contains("networks")) return error.ConflictingNetworkOptions;
        const value = try string(mode);
        if (!eq(value, "none") and !eq(value, "host")) return error.InvalidNetwork;
        try args.appendSlice(arena, &.{ "--network", value });
    } else if (settings.get("networks")) |nets| {
        if (nets == .object) {
            if (nets.object.count() == 0) return error.EmptyNetworkList;
            for (nets.object.keys(), nets.object.values()) |key, val| try self.network(&args, name, key, val);
        } else {
            const items = try array(nets);
            if (items.len == 0) return error.EmptyNetworkList;
            for (items) |net| try self.network(&args, name, try string(net), .null);
        }
    } else try self.network(&args, name, "default", .null);
    try args.append(arena, tag);
    var options = try Options.parse(self.init, args.items, .create);
    if (settings.get("entrypoint")) |value| if (value != .null) {
        options.entrypoint_args = try self.arguments(value);
    };
    if (settings.get("command")) |value| if (value != .null) {
        options.command = try self.arguments(value);
        options.clear_command = options.command.len == 0;
    };
    if (settings.get("healthcheck")) |val| options.health = try self.health(val);
    var env_files: List = .empty;
    for (options.env_files.items) |path| {
        const data = try files.readRegular(self.init, .cwd(), path, 1024 * 1024);
        const hash = @import("content.zig").hash(data);
        try env_files.append(arena, try arena.dupe(u8, &hash));
    }
    options.spec.project = .{ .name = self.name, .service = name, .owner = self.owner, .hash = try @import("buildcache.zig").key(arena, .{ .service = v, .files = env_files.items, .environment = options.env.items }) };
    return .{ .name = name, .options = options, .build = if (settings.get("build")) |build| try self.buildArgs(tag, build) else null, .force_build = force_build, .explicit_image = settings.contains("image"), .needs = if (settings.get("depends_on")) |needs| try self.depends(needs) else &.{} };
}
