//! Parse the supported Compose subset up front: multi-file overrides,
//! `include:`, `extends:`, `profiles:`, `configs:`, `secrets:`, object
//! `env_file`, `labels`, `expose`, `init`, `platform`, `shm_size`, and
//! `develop.watch`. Reject unknown settings and cycles before mutating state.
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
const Merge = @import("composemerge.zig");
const buildmounts = @import("buildmounts.zig");
const eq = Options.eq;
const Project = @This();

pub const Condition = enum { service_started, service_healthy, service_completed_successfully };
pub const Dependency = struct { service: Bytes, condition: Condition = .service_started };
pub const WatchAction = enum { sync, @"sync+restart", rebuild };
pub const WatchRule = struct { action: WatchAction, path: Bytes, target: ?Bytes = null, ignore: []const Bytes = &.{} };

pub const ResourceDef = struct {
    name: Bytes,
    is_secret: bool,
    from_env: bool,
    content: Bytes,
};

pub const StagedResource = struct {
    filename: Bytes,
    host_path: Bytes,
    target: Bytes,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u16,
    is_secret: bool,
    content: Bytes,
};

pub const Service = struct {
    name: Bytes,
    options: Options,
    build: ?[]const Bytes,
    force_build: bool = false,
    explicit_image: bool,
    needs: []const Dependency,
    profiles: []const Bytes = &.{},
    active: bool = true,
    resources: []const StagedResource = &.{},
    watch: []const WatchRule = &.{},
};

pub const Network = struct { name: Bytes, internal: bool = false, ipv6: bool = false };

pub const LoadOpts = struct {
    files: []const Bytes = &.{},
    env_files: []const Bytes = &.{},
    profiles: []const Bytes = &.{},
    project_name: ?Bytes = null,
};

init: std.process.Init,
arena: mem.Allocator,
path: Bytes,
name: Bytes,
owner: Bytes,
doc: Value,
env: Env,
active_profiles: []const Bytes = &.{},
volumes: std.StringArrayHashMapUnmanaged(Bytes) = .empty,
networks: std.StringArrayHashMapUnmanaged(Network) = .empty,
resources: std.StringArrayHashMapUnmanaged(ResourceDef) = .empty,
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
    const flist: []const Bytes = if (file) |f| &.{f} else &.{};
    return loadMulti(init, .{ .files = flist, .project_name = project_name });
}

fn loadEnvFile(init: std.process.Init, env: *Env, path: Bytes, optional: bool) !void {
    const dir_name = std.fs.path.dirname(path) orelse ".";
    const base_name = std.fs.path.basename(path);
    const dir = Dir.cwd().openDir(init.io, dir_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (optional) return else return err,
        else => return err,
    };
    defer dir.close(init.io);
    const dot = files.readRegular(init, dir, base_name, 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => if (optional) return else return err,
        else => return err,
    };
    try env.load(dot);
}

fn loadDocWithIncludes(
    init: std.process.Init,
    arena: mem.Allocator,
    file_path: Bytes,
    env: *Env,
    visited: *std.StringHashMapUnmanaged(void),
    depth: u8,
) anyerror!struct { doc: Value, dir: Bytes } {
    if (depth > 8) return error.ComposeIncludeDepthExceeded;
    const io = init.io;
    const real = try Dir.cwd().realPathFileAlloc(io, file_path, arena);
    if (visited.contains(real)) return error.CircularComposeInclude;
    try visited.put(arena, real, {});
    defer _ = visited.remove(real);

    const parent = std.fs.path.dirname(real) orelse return error.InvalidProjectPath;
    const dir = try Dir.cwd().openDir(io, parent, .{ .follow_symlinks = false });
    defer dir.close(io);
    const data = try files.readRegular(init, dir, std.fs.path.basename(real), 2 * 1024 * 1024);
    var doc = try @import("yaml.zig").parse(arena, data);
    if (doc != .object) return error.ExpectedComposeMapping;

    var merged: Value = .{ .object = Map.empty };
    if (doc.object.get("include")) |inc_val| {
        const items = try array(inc_val);
        for (items) |entry| {
            var paths: List = .empty;
            var inc_env = env.*;
            var inc_base = parent;
            if (entry == .string) {
                const exp = try env.expand(entry.string, 0);
                try paths.append(arena, try std.fs.path.resolve(arena, &.{ parent, exp }));
            } else {
                const im = try fields("include", entry, "path project_directory env_file");
                if (im.get("project_directory")) |pd| {
                    inc_base = try std.fs.path.resolve(arena, &.{ parent, try env.expand(try string(pd), 0) });
                }
                if (im.get("env_file")) |ef| {
                    const eitems = if (ef == .string) try arena.dupe(Value, &.{ef}) else try array(ef);
                    for (eitems) |ei| {
                        const ep = try std.fs.path.resolve(arena, &.{ inc_base, try env.expand(try string(ei), 0) });
                        try loadEnvFile(init, &inc_env, ep, false);
                    }
                }
                const pnode = im.get("path") orelse return error.MissingIncludePath;
                const pitems = if (pnode == .string) try arena.dupe(Value, &.{pnode}) else try array(pnode);
                for (pitems) |pi| {
                    const exp = try inc_env.expand(try string(pi), 0);
                    try paths.append(arena, try std.fs.path.resolve(arena, &.{ parent, exp }));
                }
            }
            for (paths.items) |ip| {
                const sub = try loadDocWithIncludes(init, arena, ip, &inc_env, visited, depth + 1);
                merged = try Merge.mergeTopLevel(arena, merged, sub.doc);
            }
        }
    }
    try env.apply(&doc);
    merged = try Merge.mergeTopLevel(arena, merged, doc);
    return .{ .doc = merged, .dir = parent };
}

fn resolveExtends(
    init: std.process.Init,
    arena: mem.Allocator,
    services_map: *Map,
    base_dir: Bytes,
    env: *Env,
    svc_key: Bytes,
    svc_val: Value,
    stack: *std.StringHashMapUnmanaged(void),
    depth: u8,
) anyerror!Value {
    if (svc_val != .object) return svc_val;
    const ext_val = svc_val.object.get("extends") orelse return svc_val;
    if (depth > 8) return error.ComposeExtendsDepthExceeded;
    var ext_file: ?Bytes = null;
    var target_name: Bytes = "";
    if (ext_val == .string) {
        target_name = ext_val.string;
    } else {
        const em = try fields("extends", ext_val, "file service");
        target_name = try string(em.get("service") orelse return error.MissingExtendsService);
        if (em.get("file")) |ef| ext_file = try string(ef);
    }
    const base_svc: Value = if (ext_file) |ef| blk: {
        const abs = try std.fs.path.resolve(arena, &.{ base_dir, ef });
        const cycle_key = try arena.print("{s}\x00{s}", .{ abs, target_name });
        if (stack.contains(cycle_key)) return error.CircularServiceExtends;
        try stack.put(arena, cycle_key, {});
        defer _ = stack.remove(cycle_key);

        var vis: std.StringHashMapUnmanaged(void) = .empty;
        const loaded = try loadDocWithIncludes(init, arena, abs, env, &vis, 0);
        const lsvcs = loaded.doc.object.get("services") orelse return error.UnknownService;
        if (lsvcs != .object) return error.ExpectedComposeMapping;
        const raw_target = lsvcs.object.get(target_name) orelse return error.UnknownService;
        var lmap = try lsvcs.object.clone(arena);
        break :blk try resolveExtends(init, arena, &lmap, loaded.dir, env, target_name, raw_target, stack, depth + 1);
    } else blk: {
        const cycle_key = try arena.print("self\x00{s}", .{target_name});
        if (eq(target_name, svc_key) or stack.contains(cycle_key)) return error.CircularServiceExtends;
        try stack.put(arena, cycle_key, {});
        defer _ = stack.remove(cycle_key);

        const raw_target = services_map.get(target_name) orelse return error.UnknownService;
        break :blk try resolveExtends(init, arena, services_map, base_dir, env, target_name, raw_target, stack, depth + 1);
    };
    if (base_svc != .object) return error.ExpectedComposeMapping;
    const merged = try Merge.mergeServiceMap(arena, base_svc.object, svc_val.object, true);
    return .{ .object = merged };
}

pub fn loadMulti(init: std.process.Init, opts: LoadOpts) !Project {
    const arena = init.arena.allocator();
    const io = init.io;

    var file_paths: List = .empty;
    if (opts.files.len > 0) {
        try file_paths.appendSlice(arena, opts.files);
    } else if (init.environ_map.get("COMPOSE_FILE")) |cf| {
        if (cf.len > 0) {
            var it = mem.tokenizeScalar(u8, cf, ':');
            while (it.next()) |p| try file_paths.append(arena, p);
        }
    }
    if (file_paths.items.len == 0) {
        const main_file = Dir.cwd().realPathFileAlloc(io, "compose.yaml", arena) catch |err| switch (err) {
            error.FileNotFound => Dir.cwd().realPathFileAlloc(io, "compose.yml", arena) catch return error.ComposeFileNotFound,
            else => return err,
        };
        try file_paths.append(arena, main_file);
        const pdir = std.fs.path.dirname(main_file) orelse ".";
        for ([_]Bytes{ "compose.override.yaml", "compose.override.yml" }) |ov_name| {
            const ov_path = try std.fs.path.join(arena, &.{ pdir, ov_name });
            if (Dir.cwd().access(io, ov_path, .{})) |_| {
                try file_paths.append(arena, ov_path);
                break;
            } else |_| {}
        }
    }

    const first_real = try Dir.cwd().realPathFileAlloc(io, file_paths.items[0], arena);
    const parent = std.fs.path.dirname(first_real) orelse return error.InvalidProjectPath;

    var env = Env{ .arena = arena, .host = init.environ_map };
    if (opts.env_files.len > 0) {
        for (opts.env_files) |ef| try loadEnvFile(init, &env, ef, false);
    } else {
        const dot_path = try std.fs.path.join(arena, &.{ parent, ".env" });
        try loadEnvFile(init, &env, dot_path, true);
    }

    var doc: Value = .{ .object = Map.empty };
    for (file_paths.items) |fp| {
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        const loaded = try loadDocWithIncludes(init, arena, fp, &env, &visited, 0);
        doc = try Merge.mergeTopLevel(arena, doc, loaded.doc);
    }

    // Resolve `extends:` across merged services.
    if (doc.object.getPtr("services")) |svcs_ptr| {
        if (svcs_ptr.* == .object) {
            var svcs = try svcs_ptr.object.clone(arena);
            for (svcs.keys(), svcs.values()) |sname, sval| {
                var stack: std.StringHashMapUnmanaged(void) = .empty;
                try stack.put(arena, try arena.print("self\x00{s}", .{sname}), {});
                const resolved = try resolveExtends(init, arena, &svcs, parent, &env, sname, sval, &stack, 0);
                try svcs.put(arena, sname, resolved);
            }
            svcs_ptr.* = .{ .object = svcs };
        }
    }

    const keys = try fields("top-level", doc, "name services networks volumes configs secrets include");
    const name = opts.project_name orelse env.get("COMPOSE_PROJECT_NAME") orelse if (keys.get("name")) |n| try string(n) else std.fs.path.basename(parent);
    if (!Runtime.validName(name)) return error.InvalidProjectName;
    const owner = try @import("buildcache.zig").key(arena, .{ .directory = parent, .project = name });

    var active_profiles: List = .empty;
    for (opts.profiles) |p| try active_profiles.append(arena, p);
    if (env.get("COMPOSE_PROFILES")) |cp| {
        var pit = mem.tokenizeAny(u8, cp, ", \t");
        while (pit.next()) |p| try active_profiles.append(arena, p);
    }

    var self = Project{
        .init = init,
        .arena = arena,
        .path = parent,
        .name = name,
        .owner = owner,
        .doc = doc,
        .env = env,
        .active_profiles = active_profiles.items,
    };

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
            const settings = if (v == .null) Map.empty else try fields("network", v, "internal enable_ipv6");
            const internal = if (settings.get("internal")) |flag| try boolean(flag) else false;
            const ipv6 = if (settings.get("enable_ipv6")) |flag| try boolean(flag) else false;
            try self.networks.put(arena, key, .{ .name = try self.scoped(key), .internal = internal, .ipv6 = ipv6 });
        }
    }
    try self.loadResources(keys.get("configs"), false);
    try self.loadResources(keys.get("secrets"), true);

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
    // Propagate active status transitively to dependencies so config --services,
    // build, pull, ps, logs, stop, restart, up, start and watch all agree.
    var rev = self.order.len;
    while (rev != 0) {
        rev -= 1;
        const svc = self.services.get(self.order[rev]).?;
        if (!svc.active) continue;
        for (svc.needs) |dep| {
            self.services.getPtr(dep.service).?.active = true;
        }
    }
    return self;
}

fn loadResources(self: *Project, maybe_node: ?Value, is_secret: bool) !void {
    const node = maybe_node orelse return;
    const defs = try map(node);
    const scope = if (is_secret) "secret" else "config";
    for (defs.keys(), defs.values()) |key, v| {
        if (!Runtime.validName(key)) return error.InvalidResourceName;
        const m = try fields(scope, v, "file environment external name");
        if (m.get("external")) |ext| if (try boolean(ext)) {
            return if (is_secret) error.UnsupportedExternalComposeSecret else error.UnsupportedExternalComposeConfig;
        };
        const has_file = m.get("file") != null;
        const has_env = m.get("environment") != null;
        if (has_file == has_env) return if (is_secret) error.InvalidComposeSecret else error.InvalidComposeConfig;
        const content = if (has_file) blk: {
            const rel = try string(m.get("file").?);
            const abs = try std.fs.path.resolve(self.arena, &.{ self.path, rel });
            break :blk try files.readRegular(self.init, .cwd(), abs, 2 * 1024 * 1024);
        } else blk: {
            const ename = try string(m.get("environment").?);
            break :blk self.env.get(ename) orelse return if (is_secret) error.MissingComposeSecret else error.MissingComposeConfig;
        };
        const rkey = try self.arena.print("{s}:{s}", .{ if (is_secret) "sec" else "cfg", key });
        try self.resources.put(self.arena, rkey, .{
            .name = key,
            .is_secret = is_secret,
            .from_env = has_env,
            .content = content,
        });
    }
}

pub fn stageResources(self: Project, service: Service) !void {
    if (service.resources.len == 0) return;
    const io = self.init.io;
    const rt = try files.base(self.init, .runtime);
    const root_dir = try files.private(io, .cwd(), try std.fs.path.join(self.arena, &.{ rt, "compose-resources" }));
    defer root_dir.close(io);
    const proj_dir = try files.private(io, root_dir, self.owner);
    defer proj_dir.close(io);
    const svc_dir = try files.private(io, proj_dir, service.name);
    defer svc_dir.close(io);
    for (service.resources) |res| {
        const tmp_name = try self.arena.print(".{s}.tmp", .{res.filename});
        const f = try svc_dir.createFile(io, tmp_name, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, res.content);
        _ = std.os.linux.fchmod(f.handle, res.mode);
        try svc_dir.rename(tmp_name, svc_dir, res.filename, io);
    }
}

pub fn cleanResources(self: Project) void {
    const io = self.init.io;
    const rt = files.base(self.init, .runtime) catch return;
    const path = std.fs.path.join(self.arena, &.{ rt, "compose-resources", self.owner }) catch return;
    Dir.cwd().deleteTree(io, path) catch {};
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

fn appendLabels(self: *Project, args: *List, v: Value) !void {
    const lm = try Merge.normalizeKvMap(self.arena, v);
    for (lm.keys(), lm.values()) |k, val| {
        if (k.len == 0) return error.InvalidLabel;
        if (val == .null) {
            try args.appendSlice(self.arena, &.{ "--label", k });
        } else {
            try args.appendSlice(self.arena, &.{ "--label", try self.arena.print("{s}={s}", .{ k, try string(val) }) });
        }
    }
}

fn buildArgs(self: *Project, tag: Bytes, v: Value, platform: ?Bytes) ![]const Bytes {
    var args: List = .empty;
    try args.appendSlice(self.arena, &.{ "-t", tag });
    const obj = if (v == .string) Map.empty else try fields("build", v, "context dockerfile args target");
    const raw = if (v == .string) v.string else if (obj.get("context")) |value| try string(value) else ".";
    if (mem.find(u8, raw, "://") != null) return error.LocalBuildContextRequired;
    const context = try std.fs.path.resolve(self.arena, &.{ self.path, raw });
    if (obj.get("dockerfile")) |path| try args.appendSlice(self.arena, &.{ "-f", try std.fs.path.resolve(self.arena, &.{ context, try string(path) }) });
    if (obj.get("target")) |target| try args.appendSlice(self.arena, &.{ "--target", try string(target) });
    if (platform) |plat| try args.appendSlice(self.arena, &.{ "--platform", plat });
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

fn validateExpose(v: Value) !void {
    for (try array(v)) |item| {
        const raw = try string(item);
        const stripped = if (mem.cutScalar(u8, raw, '/')) |p| blk: {
            if (!eq(p[1], "tcp") and !eq(p[1], "udp")) return error.InvalidExposePort;
            break :blk p[0];
        } else raw;
        if (mem.cutScalar(u8, stripped, '-')) |range| {
            const lo = std.fmt.parseInt(u16, range[0], 10) catch return error.InvalidExposePort;
            const hi = std.fmt.parseInt(u16, range[1], 10) catch return error.InvalidExposePort;
            if (lo == 0 or hi < lo) return error.InvalidExposePort;
        } else {
            const port = std.fmt.parseInt(u16, stripped, 10) catch return error.InvalidExposePort;
            if (port == 0) return error.InvalidExposePort;
        }
    }
}

fn parseWatch(self: *Project, dev_val: Value) ![]const WatchRule {
    const dm = try fields("develop", dev_val, "watch");
    const items = try array(dm.get("watch") orelse return &.{});
    var rules: std.ArrayList(WatchRule) = .empty;
    for (items) |entry| {
        const wm = try fields("develop.watch", entry, "action path target ignore");
        const act_str = try string(wm.get("action") orelse return error.MissingWatchAction);
        const action = std.meta.stringToEnum(WatchAction, act_str) orelse return error.InvalidWatchAction;
        const raw_path = try string(wm.get("path") orelse return error.MissingWatchPath);
        const abs_path = try std.fs.path.resolve(self.arena, &.{ self.path, raw_path });
        const target: ?Bytes = if (wm.get("target")) |t| blk: {
            const tv = try string(t);
            try files.absolute(tv);
            break :blk tv;
        } else null;
        if ((action == .sync or action == .@"sync+restart") and target == null) return error.MissingWatchTarget;
        var ignores: List = .empty;
        if (wm.get("ignore")) |ig| {
            for (try array(ig)) |pat| try ignores.append(self.arena, try string(pat));
        }
        try rules.append(self.arena, .{ .action = action, .path = abs_path, .target = target, .ignore = ignores.items });
    }
    return rules.items;
}

fn parseResourceMounts(self: *Project, service_name: Bytes, maybe_node: ?Value, is_secret: bool, out: *std.ArrayList(StagedResource), mounts: *std.ArrayList(buildmounts.Spec), hashes: *List) !void {
    const node = maybe_node orelse return;
    const rt = try files.base(self.init, .runtime);
    const stage_dir = try std.fs.path.join(self.arena, &.{ rt, "compose-resources", self.owner, service_name });
    const items = try array(node);
    const scope = if (is_secret) "service secret" else "service config";
    for (items) |item| {
        var source_name: Bytes = "";
        var target: ?Bytes = null;
        var uid: u32 = 0;
        var gid: u32 = 0;
        var mode: u16 = if (is_secret) 0o400 else 0o444;
        if (item == .string) {
            source_name = item.string;
        } else {
            const rm = try fields(scope, item, "source target uid gid mode");
            source_name = try string(rm.get("source") orelse return error.MissingResourceSource);
            if (rm.get("target")) |t| target = try string(t);
            if (rm.get("uid")) |u| uid = std.fmt.parseInt(u32, try string(u), 10) catch return error.InvalidResourceOption;
            if (rm.get("gid")) |g| gid = std.fmt.parseInt(u32, try string(g), 10) catch return error.InvalidResourceOption;
            if (rm.get("mode")) |md| mode = std.fmt.parseInt(u12, try string(md), 8) catch return error.InvalidResourceOption;
        }
        const rkey = try self.arena.print("{s}:{s}", .{ if (is_secret) "sec" else "cfg", source_name });
        const def = self.resources.get(rkey) orelse return if (is_secret) error.UndeclaredSecret else error.UndeclaredConfig;
        const resolved_target = target orelse if (is_secret)
            try self.arena.print("/run/secrets/{s}", .{source_name})
        else
            try self.arena.print("/{s}", .{source_name});
        try files.absolute(resolved_target);
        const filename = try self.arena.print("{s}_{s}", .{ if (is_secret) "sec" else "cfg", source_name });
        const host_path = try std.fs.path.join(self.arena, &.{ stage_dir, filename });
        try out.append(self.arena, .{
            .filename = filename,
            .host_path = host_path,
            .target = resolved_target,
            .uid = uid,
            .gid = gid,
            .mode = mode,
            .is_secret = is_secret,
            .content = def.content,
        });
        try mounts.append(self.arena, .{
            .kind = .secret,
            .source = host_path,
            .target = resolved_target,
            .read_only = true,
            .file = true,
            .uid = uid,
            .gid = gid,
            .mode = mode,
        });
        const h = @import("content.zig").hash(try self.arena.print("{s}\x00{s}\x00{s}\x00{d}\x00{d}\x00{o}\x00{s}", .{
            if (is_secret) "sec" else "cfg", source_name, resolved_target, uid, gid, mode, def.content,
        }));
        try hashes.append(self.arena, try self.arena.dupe(u8, &h));
    }
}

fn parseService(self: *Project, name: Bytes, v: Value) !Service {
    const settings = try fields("service", v, "image build pull_policy container_name command entrypoint environment env_file working_dir hostname user group_add " ++
        "ports volumes networks network_mode depends_on healthcheck restart read_only cap_add cap_drop " ++
        "mem_limit memswap_limit cpus cpu_shares cpuset pids_limit ulimits stop_signal stop_grace_period tty stdin_open tmpfs " ++
        "profiles configs secrets labels expose init platform shm_size extra_hosts develop x-develop");
    const arena = self.arena;
    const container = if (settings.get("container_name")) |n| try string(n) else try arena.print("{s}-{s}-1", .{ self.name, name });
    const tag = if (settings.get("image")) |val| try string(val) else if (settings.contains("build")) try std.ascii.allocLowerString(arena, try arena.print("local/{s}-{s}:latest", .{ self.name, name })) else return error.ServiceImageRequired;
    _ = try @import("registry.zig").Reference.parse(arena, tag);
    var force_build = false;
    var args: List = .empty;
    try args.appendSlice(arena, &.{ "--name", container });
    const platform_str: ?Bytes = if (settings.get("platform")) |p| try string(p) else null;
    if (platform_str) |plat| try args.appendSlice(arena, &.{ "--platform", plat });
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
    inline for (.{ "working_dir", "hostname", "user", "restart", "stop_signal", "mem_limit", "memswap_limit", "cpus", "cpu_shares", "cpuset", "pids_limit", "shm_size" }, .{ "--workdir", "--hostname", "--user", "--restart", "--stop-signal", "--memory", "--memory-swap", "--cpus", "--cpu-shares", "--cpuset-cpus", "--pids-limit", "--shm-size" }) |key, flag| {
        if (settings.get(key)) |value| try args.appendSlice(arena, &.{ flag, try string(value) });
    }
    inline for (.{ "group_add", "cap_add", "cap_drop" }, .{ "--group-add", "--cap-add", "--cap-drop" }) |key, flag| {
        if (settings.get(key)) |items| for (try array(items)) |item| try args.appendSlice(arena, &.{ flag, try string(item) });
    }
    if (settings.get("ulimits")) |lim| try self.ulimits(&args, lim);
    if (settings.get("init")) |iv| _ = try boolean(iv);
    if (settings.get("expose")) |ev| try validateExpose(ev);
    inline for (.{ "read_only", "tty", "stdin_open" }, .{ "--read-only", "--tty", "--interactive" }) |key, flag| {
        if (settings.get(key)) |value| if (try boolean(value)) try args.append(arena, flag);
    }
    if (settings.get("stop_grace_period")) |val| {
        const ms = try @import("time.zig").durationMs(try string(val));
        if (ms % 1000 != 0) return error.WholeSecondStopTimeoutRequired;
        try args.appendSlice(arena, &.{ "--stop-timeout", try arena.print("{d}", .{ms / 1000}) });
    }
    if (settings.get("env_file")) |val| {
        const items = if (val == .string or val == .object) try arena.dupe(Value, &.{val}) else try array(val);
        for (items) |item| {
            var ef_path: Bytes = "";
            var required = true;
            if (item == .string) {
                ef_path = item.string;
            } else {
                const em = try fields("env_file", item, "path required format");
                ef_path = try string(em.get("path") orelse return error.MissingEnvFilePath);
                if (em.get("required")) |rq| required = try boolean(rq);
                if (em.get("format")) |fm| {
                    const fms = try string(fm);
                    if (!eq(fms, "raw") and !eq(fms, "default")) return error.UnsupportedEnvFileFormat;
                }
            }
            const resolved_ef = try std.fs.path.resolve(arena, &.{ self.path, ef_path });
            if (!required) {
                if (Dir.cwd().access(self.init.io, resolved_ef, .{})) |_| {} else |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                }
            }
            try args.appendSlice(arena, &.{ "--env-file", resolved_ef });
        }
    }
    if (settings.get("environment")) |val| try self.appendVariables(&args, val, "--env");
    if (settings.get("labels")) |val| try self.appendLabels(&args, val);
    if (settings.get("extra_hosts")) |eh| {
        if (eh == .object) {
            for (eh.object.keys(), eh.object.values()) |hk, hv| {
                const entry = try arena.print("{s}:{s}", .{ hk, try string(hv) });
                try args.appendSlice(arena, &.{ "--add-host", try Options.parseAddHost(entry) });
            }
        } else {
            for (try array(eh)) |item| {
                const raw = try string(item);
                const norm = if (mem.cutScalar(u8, raw, '=')) |kv| try arena.print("{s}:{s}", .{ kv[0], kv[1] }) else if (mem.cutScalar(u8, raw, ':')) |_| raw else return error.InvalidAddHost;
                try args.appendSlice(arena, &.{ "--add-host", try Options.parseAddHost(norm) });
            }
        }
    }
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

    var staged_res: std.ArrayList(StagedResource) = .empty;
    var compose_mounts: std.ArrayList(buildmounts.Spec) = .empty;
    var res_hashes: List = .empty;
    try self.parseResourceMounts(name, settings.get("configs"), false, &staged_res, &compose_mounts, &res_hashes);
    try self.parseResourceMounts(name, settings.get("secrets"), true, &staged_res, &compose_mounts, &res_hashes);

    var svc_profiles: List = .empty;
    var is_active = true;
    if (settings.get("profiles")) |pv| {
        for (try array(pv)) |item| try svc_profiles.append(arena, try string(item));
        if (svc_profiles.items.len > 0) {
            is_active = false;
            outer: for (self.active_profiles) |ap| {
                if (eq(ap, "*")) {
                    is_active = true;
                    break;
                }
                for (svc_profiles.items) |sp| {
                    if (eq(ap, sp)) {
                        is_active = true;
                        break :outer;
                    }
                }
            }
        }
    }

    const watch_rules: []const WatchRule = if (settings.get("develop") orelse settings.get("x-develop")) |dv| try self.parseWatch(dv) else &.{};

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
    options.spec.compose_mounts = compose_mounts.items;
    options.spec.project = .{
        .name = self.name,
        .service = name,
        .owner = self.owner,
        .hash = try @import("buildcache.zig").key(arena, .{
            .service = v,
            .files = env_files.items,
            .environment = options.env.items,
            .resources = res_hashes.items,
        }),
    };
    return .{
        .name = name,
        .options = options,
        .build = if (settings.get("build")) |build| try self.buildArgs(tag, build, platform_str) else null,
        .force_build = force_build,
        .explicit_image = settings.contains("image"),
        .needs = if (settings.get("depends_on")) |needs| try self.depends(needs) else &.{},
        .profiles = svc_profiles.items,
        .active = is_active,
        .resources = staged_res.items,
        .watch = watch_rules,
    };
}
