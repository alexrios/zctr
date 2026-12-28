//! Scripted Buildah-style working-container operations (`from`, `config`,
//! `copy`/`add` and `run`) reusing persistent container OverlayFS layers.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const mem = std.mem;
const Bytes = []const u8;
const List = std.ArrayList(Bytes);
const Runtime = @import("containers.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const files = @import("files.zig");
const image = @import("image.zig");
const syntax = @import("buildsyntax.zig");
const buildcfg = @import("buildconfig.zig");
const policy = @import("policy.zig");
const unpacked = @import("unpacked.zig");
const users = @import("users.zig");
const overlay = @import("overlay.zig");
const layer = @import("layer.zig");
const Pack = @import("pack.zig");
const Context = @import("context.zig");
const Tree = @import("tree.zig");
const root = @import("buildroot.zig");
const engine = @import("engine.zig");

const config_file = "image_config.json";
const max_items: u32 = 1024;

pub const Overrides = struct {
    author: ?Bytes = null,
    created_by: ?Bytes = null,
    os: ?Bytes = null,
    arch: ?Bytes = null,
    variant: ?Bytes = null,
    working_dir: ?Bytes = null,
    user: ?Bytes = null,
    stop_signal: ?Bytes = null,
    env_set: []const Bytes = &.{},
    env_unset: []const Bytes = &.{},
    labels_set: []const Bytes = &.{},
    labels_unset: []const Bytes = &.{},
    ports: []const Bytes = &.{},
    ports_del: []const Bytes = &.{},
    volumes_add: []const Bytes = &.{},
    volumes_del: []const Bytes = &.{},
    entrypoint: ?[]const Bytes = null,
    clear_entrypoint: bool = false,
    cmd: ?[]const Bytes = null,
    clear_cmd: bool = false,
    shell: ?[]const Bytes = null,
    health: ?image.Health = null,
    disable_health: bool = false,
};

pub fn loadOverrides(runtime: *Runtime, id: Bytes) !Overrides {
    std.debug.assert(Runtime.validId(id));
    const path = try runtime.arena.print("{s}/{s}", .{ id, config_file });
    return files.read(runtime.init, runtime.data, path, Overrides) catch |err| switch (err) {
        error.FileNotFound => .{},
        else => return err,
    };
}

fn saveOverrides(runtime: *Runtime, id: Bytes, ov: Overrides) !void {
    std.debug.assert(Runtime.validId(id));
    const path = try runtime.arena.print("{s}/{s}", .{ id, config_file });
    try files.write(runtime.init, runtime.data, path, ov);
}

pub fn applyOverrides(arena: mem.Allocator, cfg: *image.Config, ov: Overrides) !void {
    std.debug.assert(cfg.os.len > 0);
    if (ov.os) |os_name| cfg.os = os_name;
    if (ov.arch) |cpu| cfg.architecture = cpu;
    if (ov.variant) |v| cfg.variant = if (v.len == 0) null else v;
    var defaults = cfg.config orelse image.Defaults{};
    var env_map: syntax.Vars = .empty;
    try syntax.importEnv(arena, &env_map, defaults.Env orelse &.{});
    for (ov.env_unset) |k| _ = env_map.orderedRemove(k);
    for (ov.env_set) |pair| {
        const kv = mem.cutScalar(u8, pair, '=') orelse return error.InvalidEnvironment;
        try env_map.put(arena, kv[0], kv[1]);
    }
    if (env_map.count() > 0 or defaults.Env != null) defaults.Env = try syntax.env(arena, env_map);
    try applyMapOverrides(arena, &defaults, ov);
    if (ov.working_dir) |wd| defaults.WorkingDir = wd;
    if (ov.user) |u| defaults.User = u;
    if (ov.stop_signal) |sig| defaults.StopSignal = sig;
    if (ov.shell) |sh| defaults.Shell = sh;
    if (ov.clear_entrypoint) {
        defaults.Entrypoint = null;
        if (ov.cmd == null and !ov.clear_cmd) defaults.Cmd = null;
    } else if (ov.entrypoint) |ep| {
        defaults.Entrypoint = ep;
        if (ov.cmd == null and !ov.clear_cmd) defaults.Cmd = null;
    }
    if (ov.clear_cmd) defaults.Cmd = null else if (ov.cmd) |c| defaults.Cmd = c;
    if (ov.disable_health) defaults.Healthcheck = .{ .Test = &.{"NONE"} } else if (ov.health) |hc| defaults.Healthcheck = hc;
    cfg.config = defaults;
}

fn cloneObject(arena: mem.Allocator, input: ?std.json.Value) !std.json.ObjectMap {
    if (input) |v| if (v == .object) return v.object.clone(arena);
    return .empty;
}

fn applyMapOverrides(arena: mem.Allocator, defaults: *image.Defaults, ov: Overrides) !void {
    if (ov.labels_set.len > 0 or ov.labels_unset.len > 0) {
        var labels = try cloneObject(arena, defaults.Labels);
        for (ov.labels_unset) |k| _ = labels.orderedRemove(k);
        for (ov.labels_set) |pair| {
            const kv = mem.cutScalar(u8, pair, '=') orelse return error.InvalidLabel;
            try labels.put(arena, kv[0], .{ .string = kv[1] });
        }
        defaults.Labels = .{ .object = labels };
    }
    if (ov.ports.len > 0 or ov.ports_del.len > 0) {
        var ports = try cloneObject(arena, defaults.ExposedPorts);
        for (ov.ports_del) |p| _ = ports.orderedRemove(p);
        for (ov.ports) |port| try ports.put(arena, port, .{ .object = .empty });
        defaults.ExposedPorts = .{ .object = ports };
    }
    if (ov.volumes_add.len > 0 or ov.volumes_del.len > 0) {
        var vols = try cloneObject(arena, defaults.Volumes);
        for (ov.volumes_del) |v| _ = vols.orderedRemove(v);
        for (ov.volumes_add) |v| try vols.put(arena, v, .{ .object = .empty });
        defaults.Volumes = .{ .object = vols };
    }
}

pub fn from(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    var name: ?Bytes = null;
    var pull: image.Policy = .missing;
    var platform: ?image.Platform = null;
    var userns: ?Bytes = null;
    var target: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (try Options.value(args, &i, "--name")) |v| {
            if (name != null or !Runtime.validName(v)) return error.InvalidContainerName;
            name = v;
        } else if (eq(a, "--pull")) {
            pull = .always;
        } else if (try Options.value(args, &i, "--pull")) |v| {
            pull = std.meta.stringToEnum(image.Policy, v) orelse return error.InvalidPullPolicy;
        } else if (try Options.value(args, &i, "--platform")) |v| {
            platform = try image.Platform.parse(v);
        } else if (try Options.value(args, &i, "--userns")) |v| {
            userns = v;
        } else if (!mem.startsWith(u8, a, "-") and target == null) {
            target = a;
        } else return error.Usage;
    }
    const base_name = target orelse return error.Usage;
    var create_args: List = .empty;
    if (name) |n| try create_args.appendSlice(arena, &.{ "--name", n });
    if (userns) |ns| try create_args.appendSlice(arena, &.{ "--userns", ns });
    try create_args.appendSlice(arena, &.{ "--pull", @tagName(pull), "--network", "none" });
    if (platform) |p| {
        const plat_str = if (p.variant) |v| try arena.print("linux/{s}/{s}", .{ p.architecture, v }) else try arena.print("linux/{s}", .{p.architecture});
        try create_args.appendSlice(arena, &.{ "--platform", plat_str });
    }
    try create_args.appendSlice(arena, &.{ base_name, "/bin/sh" });
    return engine.launch(init, create_args.items, true, null);
}

fn removeKeyPrefix(list: *List, key: Bytes) void {
    var idx: usize = 0;
    while (idx < list.items.len) {
        const kv = mem.cutScalar(u8, list.items[idx], '=');
        if (kv != null and eq(kv.?[0], key)) {
            _ = list.orderedRemove(idx);
        } else {
            idx += 1;
        }
    }
}

fn parseCmdArg(arena: mem.Allocator, shell: ?[]const Bytes, raw: Bytes) ![]const Bytes {
    if (mem.startsWith(u8, raw, "[")) return syntax.jsonArgs(arena, raw);
    return syntax.command(arena, shell, raw);
}

fn removeExact(list: *List, val: Bytes) void {
    var idx: usize = 0;
    while (idx < list.items.len) {
        if (eq(list.items[idx], val)) {
            _ = list.orderedRemove(idx);
        } else {
            idx += 1;
        }
    }
}

pub fn config(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    if (args.len == 0) return error.Usage;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const target_name = args[args.len - 1];
    if (mem.startsWith(u8, target_name, "-")) return error.Usage;
    const guard = try runtime.guard();
    defer guard.close(init.io);
    const entry = try runtime.lookupLocked(target_name);
    if (entry.active) return error.StopContainerForFilesystemAccess;
    const fs_lock = try runtime.filesystem(entry.id);
    defer fs_lock.close(init.io);
    const def = try runtime.definition(entry.id);
    var base_shell: ?[]const Bytes = null;
    if (def.spec.digest) |digest| {
        var store = try image.Store.openCache(init, .read);
        defer store.close();
        store.target = null;
        const img = try store.inspect(digest);
        if (img.config.config) |d| base_shell = d.Shell;
    }
    var ov = try loadOverrides(&runtime, entry.id);
    try parseConfigFlags(arena, args[0 .. args.len - 1], base_shell, &ov);
    try saveOverrides(&runtime, entry.id, ov);
    return files.stdout(init, "{s}\n", .{entry.id});
}

fn parseConfigFlags(arena: mem.Allocator, args: []const Bytes, base_shell: ?[]const Bytes, ov: *Overrides) !void {
    var env_set: List = .empty;
    try env_set.appendSlice(arena, ov.env_set);
    var env_unset: List = .empty;
    try env_unset.appendSlice(arena, ov.env_unset);
    var labels_set: List = .empty;
    try labels_set.appendSlice(arena, ov.labels_set);
    var labels_unset: List = .empty;
    try labels_unset.appendSlice(arena, ov.labels_unset);
    var ports: List = .empty;
    try ports.appendSlice(arena, ov.ports);
    var ports_del: List = .empty;
    try ports_del.appendSlice(arena, ov.ports_del);
    var vols_add: List = .empty;
    try vols_add.appendSlice(arena, ov.volumes_add);
    var vols_del: List = .empty;
    try vols_del.appendSlice(arena, ov.volumes_del);
    var hc = ov.health orelse image.Health{};
    var hc_touched = false;
    var pending_cmd: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (i >= max_items) return error.TooManyArguments;
        if (try Options.value(args, &i, "--author")) |v| {
            ov.author = v;
        } else if (try Options.value(args, &i, "--created-by")) |v| {
            ov.created_by = v;
        } else if (try Options.value(args, &i, "--os")) |v| {
            if (!eq(v, "linux")) return error.InvalidPlatform;
            ov.os = v;
        } else if (try Options.value(args, &i, "--arch")) |v| {
            const p = try image.Platform.parse(try arena.print("linux/{s}", .{v}));
            ov.arch = p.architecture;
        } else if (try Options.value(args, &i, "--variant")) |v| {
            ov.variant = v;
        } else if (try Options.value(args, &i, "--workingdir") orelse try Options.value(args, &i, "-w")) |v| {
            try files.absolute(v);
            ov.working_dir = v;
        } else if (try Options.value(args, &i, "--user") orelse try Options.value(args, &i, "-u")) |v| {
            ov.user = v;
        } else if (try Options.value(args, &i, "--stop-signal")) |v| {
            _ = try Options.signal(v);
            ov.stop_signal = v;
        } else if (try Options.value(args, &i, "--env") orelse try Options.value(args, &i, "-e")) |v| {
            if (mem.findScalar(u8, v, '=') != null) {
                const kv = mem.cutScalar(u8, v, '=').?;
                if (!syntax.nameValid(kv[0])) return error.InvalidEnvironment;
                removeKeyPrefix(&env_set, kv[0]);
                removeExact(&env_unset, kv[0]);
                try env_set.append(arena, v);
            } else if (mem.cutSuffix(u8, v, "-")) |k| {
                if (!syntax.nameValid(k)) return error.InvalidEnvironment;
                removeKeyPrefix(&env_set, k);
                removeExact(&env_unset, k);
                try env_unset.append(arena, k);
            } else return error.InvalidEnvironment;
        } else if (try Options.value(args, &i, "--label") orelse try Options.value(args, &i, "-l")) |v| {
            if (mem.findScalar(u8, v, '=') != null) {
                const kv = mem.cutScalar(u8, v, '=').?;
                if (kv[0].len == 0) return error.InvalidLabel;
                removeKeyPrefix(&labels_set, kv[0]);
                removeExact(&labels_unset, kv[0]);
                try labels_set.append(arena, v);
            } else if (mem.cutSuffix(u8, v, "-")) |k| {
                if (k.len == 0) return error.InvalidLabel;
                removeKeyPrefix(&labels_set, k);
                removeExact(&labels_unset, k);
                try labels_unset.append(arena, k);
            } else return error.InvalidLabel;
        } else if (try Options.value(args, &i, "--port") orelse try Options.value(args, &i, "-p")) |v| {
            if (mem.cutSuffix(u8, v, "-")) |del| {
                var tmp = image.Defaults{};
                try buildcfg.apply(arena, &tmp, .empty, .{ .number = 1, .op = .EXPOSE, .value = del }, false);
                for (tmp.ExposedPorts.?.object.keys()) |k| {
                    removeExact(&ports, k);
                    removeExact(&ports_del, k);
                    try ports_del.append(arena, k);
                }
            } else {
                var tmp = image.Defaults{};
                try buildcfg.apply(arena, &tmp, .empty, .{ .number = 1, .op = .EXPOSE, .value = v }, false);
                for (tmp.ExposedPorts.?.object.keys()) |k| {
                    removeExact(&ports, k);
                    removeExact(&ports_del, k);
                    try ports.append(arena, k);
                }
            }
        } else if (try Options.value(args, &i, "--volume") orelse try Options.value(args, &i, "-v")) |v| {
            if (mem.cutSuffix(u8, v, "-")) |del| {
                try files.absolute(del);
                removeExact(&vols_add, del);
                removeExact(&vols_del, del);
                try vols_del.append(arena, del);
            } else {
                try @import("volumes.zig").checkDestination(v);
                removeExact(&vols_add, v);
                removeExact(&vols_del, v);
                try vols_add.append(arena, v);
            }
        } else if (try Options.value(args, &i, "--shell")) |v| {
            const sh = try syntax.jsonArgs(arena, v);
            if (sh.len == 0 or sh[0].len == 0) return error.InvalidShell;
            ov.shell = sh;
        } else if (try Options.value(args, &i, "--entrypoint")) |v| {
            if (v.len == 0 or eq(v, "[]")) {
                ov.clear_entrypoint = true;
                ov.entrypoint = null;
            } else {
                ov.clear_entrypoint = false;
                ov.entrypoint = if (mem.startsWith(u8, v, "[")) try syntax.jsonArgs(arena, v) else try syntax.words(arena, .empty, v);
            }
        } else if (try Options.value(args, &i, "--cmd")) |v| {
            if (v.len == 0 or eq(v, "[]")) {
                ov.clear_cmd = true;
                ov.cmd = null;
                pending_cmd = null;
            } else {
                ov.clear_cmd = false;
                pending_cmd = v;
            }
        } else if (try parseHealthFlag(&hc, &hc_touched, &ov.disable_health, arena, args, &i)) {
            continue;
        } else return error.Usage;
    }
    if (pending_cmd) |raw_cmd| {
        ov.cmd = try parseCmdArg(arena, ov.shell orelse base_shell, raw_cmd);
    }
    if (hc_touched and !ov.disable_health) {
        _ = try (policy.Overrides{}).resolve(arena, .{ .Healthcheck = hc });
        ov.health = hc;
    }
    ov.env_set = env_set.items;
    ov.env_unset = env_unset.items;
    ov.labels_set = labels_set.items;
    ov.labels_unset = labels_unset.items;
    ov.ports = ports.items;
    ov.ports_del = ports_del.items;
    ov.volumes_add = vols_add.items;
    ov.volumes_del = vols_del.items;
}

fn parseHealthFlag(hc: *image.Health, touched: *bool, disable: *bool, arena: mem.Allocator, args: []const Bytes, i: *usize) !bool {
    if (try Options.value(args, i, "--healthcheck")) |v| {
        if (std.ascii.eqlIgnoreCase(v, "NONE") or v.len == 0) {
            disable.* = true;
            return true;
        }
        disable.* = false;
        touched.* = true;
        const pair = syntax.first(v);
        if (std.ascii.eqlIgnoreCase(pair[0], "CMD") and pair[1].len > 0) {
            hc.Test = if (pair[1][0] == '[') try mem.concat(arena, Bytes, &.{ &.{"CMD"}, try syntax.jsonArgs(arena, pair[1]) }) else try arena.dupe(Bytes, &.{ "CMD-SHELL", pair[1] });
        } else if (std.ascii.eqlIgnoreCase(pair[0], "CMD-SHELL") and pair[1].len > 0) {
            hc.Test = try arena.dupe(Bytes, &.{ "CMD-SHELL", pair[1] });
        } else {
            hc.Test = try arena.dupe(Bytes, &.{ "CMD-SHELL", v });
        }
    } else if (try Options.value(args, i, "--healthcheck-interval")) |v| {
        touched.* = true;
        hc.Interval = try policy.duration(v);
    } else if (try Options.value(args, i, "--healthcheck-timeout")) |v| {
        touched.* = true;
        hc.Timeout = try policy.duration(v);
    } else if (try Options.value(args, i, "--healthcheck-start-period")) |v| {
        touched.* = true;
        hc.StartPeriod = if (eq(v, "0s")) 0 else try policy.duration(v);
    } else if (try Options.value(args, i, "--healthcheck-start-interval")) |v| {
        touched.* = true;
        hc.StartInterval = try policy.duration(v);
    } else if (try Options.value(args, i, "--healthcheck-retries")) |v| {
        touched.* = true;
        hc.Retries = std.fmt.parseInt(u32, v, 10) catch return error.InvalidHealthRetries;
        if (hc.Retries == 0) return error.InvalidHealthRetries;
    } else return false;
    return true;
}

const CopyTask = union(enum) {
    resolve: Bytes,
    extract: Bytes,
};

pub fn copy(init: std.process.Init, args: []const Bytes, is_add: bool) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var owner: ?Pack.Owner = null;
    var mode: ?u16 = null;
    var from_ref: ?Bytes = null;
    var pos: usize = 0;
    while (pos < args.len and mem.startsWith(u8, args[pos], "-")) : (pos += 1) {
        if (eq(args[pos], "--")) {
            pos += 1;
            break;
        }
        if (try Options.value(args, &pos, "--chown")) |v| {
            const ids = mem.cutScalar(u8, v, ':');
            const uid = std.fmt.parseInt(u32, if (ids) |p| p[0] else v, 10) catch return error.NumericBuildOwnerRequired;
            const gid = if (ids) |p| std.fmt.parseInt(u32, p[1], 10) catch return error.NumericBuildOwnerRequired else uid;
            owner = .{ .uid = uid, .gid = gid };
        } else if (try Options.value(args, &pos, "--chmod")) |v| {
            mode = std.fmt.parseInt(u9, v, 8) catch return error.InvalidFileMode;
        } else if (!is_add) {
            if (try Options.value(args, &pos, "--from")) |v| {
                from_ref = v;
                continue;
            }
            return error.Usage;
        } else return error.Usage;
    }
    if (args.len < pos + 3) return error.Usage;
    const container = args[pos];
    const sources = args[pos + 1 .. args.len - 1];
    const raw_dest = args[args.len - 1];
    if (is_add) for (sources) |src| {
        if (mem.find(u8, src, "://") != null) return error.OnlyLocalSources;
        for ([_]Bytes{ ".tar", ".tgz", ".tar.gz", ".tar.xz", ".tar.bz2", ".tar.zst" }) |suf| {
            if (mem.endsWith(u8, src, suf)) return error.AddArchiveUnsupported;
        }
    };
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const guard = try runtime.guard();
    var guard_open = true;
    defer if (guard_open) guard.close(io);
    const entry = try runtime.lookupLocked(container);
    if (entry.active) return error.StopContainerForFilesystemAccess;
    const def = try runtime.definition(entry.id);
    if (def.spec.rootfs != null) return error.ImageFilesystemRequired;
    if (def.spec.read_only) return error.ReadOnlyContainer;
    if (def.spec.userns == .single) if (owner) |o| {
        if (o.uid != 0 or o.gid != 0) return error.UserRequiresSubordinateIds;
    };
    const fs_lock = try runtime.filesystem(entry.id);
    defer fs_lock.close(io);
    const ov = try loadOverrides(&runtime, entry.id);
    guard.close(io);
    guard_open = false;

    var store = try image.Store.open(init, "local", .never);
    defer store.close();
    store.target = null;
    const img = try store.inspect(def.spec.digest.?);
    for (img.layers) |desc| try store.ensureLayer(desc);
    const bundle_path = try std.fs.path.join(arena, &.{ runtime.path, entry.id });
    const layers = try unpacked.prepare(&store, img, bundle_path, try runtime.storage(entry.id));
    defer layers.close(io);

    var cfg = img.config;
    try applyOverrides(arena, &cfg, ov);
    const wd = buildcfg.cwd(cfg.config orelse .{});
    const abs_dest = try syntax.path(arena, wd, raw_dest);
    var plan = Context.Plan{
        .sources = sources,
        .dest = abs_dest,
        .directory = eq(raw_dest, ".") or mem.endsWith(u8, raw_dest, "/") or mem.endsWith(u8, raw_dest, "/."),
        .owner = owner,
        .mode = mode,
    };
    if (!plan.directory and sources.len > 1) return error.CopyRequiresDirectory;
    const bundle_dir = try runtime.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    defer bundle_dir.close(io);
    if (!eq(plan.dest, "/")) {
        const resolved = try runCopyHelper(init, bundle_dir, fs_lock, layers, .{ .resolve = plan.dest }, null);
        plan.dest = resolved.path;
        plan.directory = plan.directory or resolved.directory;
    }
    const tar = try store.temporary();
    defer tar.close(io);
    if (from_ref) |src_name| {
        try archiveFromSource(init, &store, img.platform, src_name, plan, tar);
    } else {
        try archiveHostSources(init, plan, tar);
    }
    _ = try runCopyHelper(init, bundle_dir, fs_lock, layers, .{ .extract = plan.dest }, tar);
    return 0;
}

fn archiveFromSource(init: std.process.Init, store: *image.Store, plat: image.Platform, src_name: Bytes, plan: Context.Plan, tar: Io.File) !void {
    var ext = try image.Store.open(init, src_name, .missing);
    defer ext.close();
    ext.target = plat;
    ext.publish_reference = false;
    const src_img = try ext.resolve();
    const copied = try root.execute(init, store, src_img, .{ .network = "none" }, .{ .copy = plan });
    const blob = try store.dir.openFile(init.io, try store.blobPath(copied.digest), .{ .follow_symlinks = false });
    defer blob.close(init.io);
    var reader = blob.reader(init.io, &.{});
    var buf: [16384]u8 = undefined;
    var writer = tar.writer(init.io, &buf);
    const n = try writer.interface.sendFileAll(&reader, .limited(copied.size));
    if (n != copied.size) return error.SizeMismatch;
    try writer.interface.flush();
}

fn checkOutsideEngine(init: std.process.Init, host_path: Bytes, tree: bool) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    for ([_]Bytes{ try image.cachePath(init), try files.base(init, .config), try files.base(init, .data), try files.base(init, .runtime) }) |p| {
        const protected = Dir.cwd().realPathFileAlloc(io, p, arena) catch |err| switch (err) {
            error.FileNotFound => p,
            else => return err,
        };
        if (eq(host_path, protected) or mem.startsWith(u8, host_path, try arena.print("{s}/", .{protected})) or
            (tree and mem.startsWith(u8, protected, try arena.print("{s}/", .{host_path}))))
        {
            return error.EngineStorageBindForbidden;
        }
    }
}

fn archiveHostSources(init: std.process.Init, plan: Context.Plan, tar: Io.File) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var writer = try Pack.open(init, .{}, tar);
    defer writer.close();
    writer.mode = plan.mode;
    writer.owner = plan.owner orelse Pack.Owner{};
    writer.host_context = true;
    var seen = std.StringHashMapUnmanaged(void).empty;
    for (plan.sources) |raw| {
        if (raw.len == 0 or mem.find(u8, raw, "://") != null) return error.OnlyLocalSources;
        const trimmed = mem.trimEnd(u8, raw, "/");
        const base = std.fs.path.basename(if (trimmed.len == 0) raw else trimmed);
        const dir_part = if (trimmed.len == 0) "/" else std.fs.path.dirname(trimmed) orelse ".";
        const parent_real = try Dir.cwd().realPathFileAlloc(io, dir_part, arena);
        try checkOutsideEngine(init, parent_real, false);
        if (eq(base, "..")) return error.InvalidBuildSource;
        if (eq(base, ".") or trimmed.len == 0) {
            if (eq(parent_real, "/")) return error.HostRootForbidden;
            try checkOutsideEngine(init, parent_real, true);
            const src_dir = try Dir.cwd().openDir(io, parent_real, .{ .iterate = true });
            defer src_dir.close(io);
            try archiveDirContents(io, arena, &writer, &seen, src_dir, plan.dest[1..], 0);
            continue;
        }
        const src_dir = try Dir.cwd().openDir(io, parent_real, .{ .iterate = true });
        defer src_dir.close(io);
        const sub_plan = Context.Plan{
            .sources = &.{base},
            .dest = plan.dest,
            .directory = plan.directory,
            .owner = plan.owner,
            .mode = plan.mode,
        };
        try appendHostMatch(init, &writer, &seen, src_dir, parent_real, sub_plan, base, mem.endsWith(u8, raw, "/"));
    }
    try writer.finish();
}

extern "c" fn fnmatch(pattern: [*:0]const u8, name: [*:0]const u8, flags: c_int) c_int;

fn appendHostMatch(init: std.process.Init, writer: *Pack, seen: *std.StringHashMapUnmanaged(void), dir: Dir, parent_real: Bytes, plan: Context.Plan, base: Bytes, trailing_slash: bool) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const wild = mem.findAny(u8, base, "*?[") != null;
    var matches: List = .empty;
    if (wild) {
        var it = dir.iterate();
        const pat = try std.posix.toPosixPath(base);
        while (try it.next(io)) |item| {
            const candidate = try std.posix.toPosixPath(item.name);
            if (fnmatch(&pat, &candidate, 0) == 0) try matches.append(arena, try arena.dupe(u8, item.name));
        }
        mem.sortUnstable(Bytes, matches.items, {}, struct {
            fn lt(_: void, a: Bytes, b: Bytes) bool {
                return mem.lessThan(u8, a, b);
            }
        }.lt);
    } else try matches.append(arena, base);
    if (matches.items.len == 0) return error.BuildSourceMissingOrExcluded;
    for (matches.items) |name| {
        const st = try Tree.stat(dir, name);
        const is_dir = st.mode & 0o170000 == 0o040000;
        const full = try std.fs.path.join(arena, &.{ parent_real, name });
        try checkOutsideEngine(init, full, is_dir);
        if (is_dir and !wild and (trailing_slash or !plan.directory)) {
            const sub = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            defer sub.close(io);
            try archiveDirContents(io, arena, writer, seen, sub, plan.dest[1..], 0);
            continue;
        }
        const out = if ((plan.directory or wild) and (!is_dir or wild or plan.directory))
            try std.fs.path.join(arena, &.{ plan.dest[1..], name })
        else
            plan.dest[1..];
        try archiveEntry(io, arena, writer, seen, dir, name, out, st, 0);
    }
}

fn archiveDirContents(io: Io, arena: mem.Allocator, writer: *Pack, seen: *std.StringHashMapUnmanaged(void), dir: Dir, dest: Bytes, depth: u16) anyerror!void {
    if (depth > 128) return error.BuildContextLimit;
    var names: List = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |item| try names.append(arena, try arena.dupe(u8, item.name));
    mem.sortUnstable(Bytes, names.items, {}, struct {
        fn lt(_: void, a: Bytes, b: Bytes) bool {
            return mem.lessThan(u8, a, b);
        }
    }.lt);
    for (names.items) |name| {
        const st = try Tree.stat(dir, name);
        const out = if (dest.len == 0) name else try std.fs.path.join(arena, &.{ dest, name });
        try archiveEntry(io, arena, writer, seen, dir, name, out, st, depth + 1);
    }
}

fn archiveEntry(io: Io, arena: mem.Allocator, writer: *Pack, seen: *std.StringHashMapUnmanaged(void), dir: Dir, name: Bytes, dest: Bytes, st: linux.Statx, depth: u16) anyerror!void {
    if (depth > 128 or dest.len == 0 or dest.len >= Dir.max_path_bytes) return error.BuildContextLimit;
    var parts = mem.tokenizeScalar(u8, dest, '/');
    while (parts.next()) |part| if (mem.startsWith(u8, part, ".wh.")) return error.ReservedWhiteoutName;
    if ((try seen.getOrPut(arena, try arena.dupe(u8, dest))).found_existing) return error.DuplicateCopyDestination;
    try writer.add(dir, name, dest, st);
    if (st.mode & 0o170000 == 0o040000) {
        const child = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
        defer child.close(io);
        try archiveDirContents(io, arena, writer, seen, child, dest, depth);
    }
}

fn runCopyHelper(init: std.process.Init, bundle_dir: Dir, fs_lock: Io.File, layers: unpacked.Layers, task: CopyTask, tar: ?Io.File) !root.Destination {
    const arena = init.arena.allocator();
    const io = init.io;
    const out = if (task == .resolve) blk: {
        const fd = linux.memfd_create("zctr-dest", linux.MFD.CLOEXEC);
        if (linux.errno(fd) != .SUCCESS) return error.ProcessConfigUnavailable;
        break :blk Io.File{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    } else null;
    defer if (out) |f| f.close(io);
    var argv: List = .empty;
    try argv.appendSlice(arena, &.{
        "/proc/self/exe",
        "__work-copy",
        try std.json.Stringify.valueAlloc(arena, task, .{}),
        try arena.print("{d}", .{if (tar) |t| t.handle else @as(linux.fd_t, -1)}),
    });
    if (layers.file_whiteouts) try argv.append(arena, "--whiteouts");
    for (layers.dirs) |d| try argv.append(arena, try arena.print("{d}", .{d.handle}));
    const files_inherit: []const Io.File = if (tar) |t| &.{ fs_lock, t } else &.{fs_lock};
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .dir = bundle_dir },
        .inherit_files = files_inherit,
        .inherit_dirs = layers.dirs,
        .stdin = .ignore,
        .stdout = if (out) |f| .{ .file = f } else .inherit,
        .stderr = .inherit,
    });
    if (!(try child.wait(io)).success()) return if (task == .resolve) error.InvalidCopyDestination else error.CopyFailed;
    if (out) |f| {
        var buf: [Dir.max_path_bytes * 4 + 64]u8 = undefined;
        const n = try f.readPositionalAll(io, &buf, 0);
        const res = try std.json.parseFromSliceLeaky(root.Destination, arena, buf[0..n], .{ .allocate = .alloc_always });
        try files.absolute(res.path);
        return res;
    }
    return .{ .path = "/", .directory = false };
}

pub fn copyInternal(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len < 2) return error.InvalidBundle;
    const arena = init.arena.allocator();
    const io = init.io;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const path = try std.process.currentPathAlloc(io, arena);
    try runtime.checkBundle(path);
    const id = std.fs.path.basename(path);
    const def = try runtime.definition(id);
    const task = try std.json.parseFromSliceLeaky(CopyTask, arena, args[0], .{});
    const tar_fd = try std.fmt.parseInt(linux.fd_t, args[1], 10);
    const storage = try runtime.storage(id);
    try users.enter(init, def.spec);
    try overlay.enter(io, arena, args[2..], storage, def.spec);
    const merged = try Dir.cwd().openDir(io, overlay.merged, .{ .iterate = true, .follow_symlinks = false });
    defer merged.close(io);
    switch (task) {
        .resolve => |dest| return files.json(init, try root.resolveDestination(init, merged, dest)),
        .extract => {
            if (tar_fd < 3) return error.InvalidBundle;
            const owners_fd = linux.memfd_create("zctr-owners", linux.MFD.CLOEXEC);
            if (linux.errno(owners_fd) != .SUCCESS) return error.ProcessConfigUnavailable;
            const owners_file = Io.File{ .handle = @intCast(owners_fd), .flags = .{ .nonblocking = false } };
            defer owners_file.close(io);
            _ = try layer.extract(io, merged, .{ .handle = tar_fd, .flags = .{ .nonblocking = false } }, owners_file);
            if (def.spec.userns != .single) try applyExtractedOwners(io, merged, owners_file, def.spec);
            return 0;
        },
    }
}

fn applyExtractedOwners(io: Io, merged: Dir, owners_file: Io.File, spec: Options.Spec) !void {
    if (linux.lseek(owners_file.handle, 0, linux.SEEK.SET) != 0) return error.ArchiveSeekFailed;
    var buf: [8192]u8 = undefined;
    var reader = owners_file.reader(io, &buf);
    var meta: [10]u8 = undefined;
    while (true) {
        const got = try reader.interface.readSliceShort(&meta);
        if (got == 0) return;
        if (got != meta.len) return error.InvalidArchive;
        const uid = mem.readInt(u32, meta[0..4], .little);
        const gid = mem.readInt(u32, meta[4..8], .little);
        const len = mem.readInt(u16, meta[8..10], .little);
        if (len == 0 or len >= Dir.max_path_bytes) return error.InvalidArchive;
        const rel = try reader.interface.take(len);
        const parent = try layer.openPath(io, merged, std.fs.path.dirname(rel) orelse "", false);
        defer parent.close(io);
        try files.chown(parent, std.fs.path.basename(rel), users.outer(uid, spec.keep_uid), users.outer(gid, spec.keep_gid));
    }
}

pub fn runStep(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var net_mode: ?Bytes = null;
    var user_override: ?Bytes = null;
    var wd_override: ?Bytes = null;
    var extra_env: List = .empty;
    var pos: usize = 0;
    while (pos < args.len and mem.startsWith(u8, args[pos], "-")) : (pos += 1) {
        if (eq(args[pos], "--")) {
            pos += 1;
            break;
        }
        if (try Options.value(args, &pos, "--network")) |v| {
            if (!eq(v, "none") and !eq(v, "pasta") and !eq(v, "host")) return error.InvalidBuildNetwork;
            net_mode = v;
        } else if (try Options.value(args, &pos, "--user") orelse try Options.value(args, &pos, "-u")) |v| {
            user_override = v;
        } else if (try Options.value(args, &pos, "--workingdir") orelse try Options.value(args, &pos, "-w")) |v| {
            try files.absolute(v);
            wd_override = v;
        } else if (try Options.value(args, &pos, "--env") orelse try Options.value(args, &pos, "-e")) |v| {
            if (mem.findScalar(u8, v, '=') == null) return error.InvalidEnvironment;
            try extra_env.append(arena, v);
        } else return error.Usage;
    }
    if (pos >= args.len) return error.Usage;
    const container = args[pos];
    pos += 1;
    if (pos < args.len and eq(args[pos], "--")) pos += 1;
    if (pos >= args.len) return error.Usage;
    const cmd_argv = args[pos..];

    var runtime = try Runtime.open(init);
    defer runtime.close();
    const bundle = try runtime.claim(container);
    defer bundle.close(&runtime, true);
    const saved_def = try runtime.definition(bundle.id);
    if (saved_def.spec.rootfs != null) return error.ImageFilesystemRequired;
    const ov = try loadOverrides(&runtime, bundle.id);
    var store = try image.Store.openCache(init, .read);
    defer store.close();
    store.target = null;
    const img = try store.inspect(saved_def.spec.digest.?);
    if (!img.platform.matches(.{})) return error.ForeignBuildRunUnsupported;
    for (img.layers) |desc| try store.ensureLayer(desc);
    const layers = try unpacked.prepare(&store, img, bundle.path, try runtime.storage(bundle.id));
    defer layers.close(io);

    var cfg = img.config;
    try applyOverrides(arena, &cfg, ov);
    const defaults = cfg.config orelse image.Defaults{};
    var env_vars: syntax.Vars = .empty;
    try syntax.importEnv(arena, &env_vars, defaults.Env orelse &.{});
    try syntax.importEnv(arena, &env_vars, extra_env.items);
    if (!env_vars.contains("PATH")) try env_vars.put(arena, "PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");

    var step_def = saved_def;
    step_def.spec.argv = cmd_argv;
    step_def.spec.env = try syntax.env(arena, env_vars);
    step_def.spec.cwd = wd_override orelse buildcfg.cwd(defaults);
    step_def.spec.user = user_override orelse defaults.User orelse saved_def.spec.user;
    step_def.spec.network = net_mode orelse "pasta";
    step_def.spec.build_step = true;
    step_def.spec.health = null;
    step_def.spec.restart = .{};
    try users.select(init, &step_def.spec, user_override == null);
    try files.write(init, bundle.dir, "step.json", step_def);
    defer bundle.dir.deleteFile(io, "step.json") catch {};
    return engine.startBundle(&runtime, bundle, layers, false);
}
