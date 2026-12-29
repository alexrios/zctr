//! Incremental rootless builds. A stage is an OCI image plus scoped ARGs.
//! Only a fully verified target is published under the requested tag.
const std = @import("std");
const io_std = std.Io;
const Dir = io_std.Dir;
const mem = std.mem;
const Bytes = []const u8;
const Runtime = @import("containers.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const files = @import("files.zig");
const image = @import("image.zig");
const Reference = @import("registry.zig").Reference;
const cache = @import("buildcache.zig");
const mounts_mod = @import("buildmounts.zig");
const Content = @import("content.zig");
const syntax = @import("buildsyntax.zig");
const config = @import("buildconfig.zig");
const Context = @import("context.zig");
const root = @import("buildroot.zig");
const unpacked = @import("unpacked.zig");
const Vars = syntax.Vars;
const Builder = @This();

const Opt = struct {
    tag: ?Bytes = null,
    file: ?Bytes = null,
    target: ?Bytes = null,
    platform: ?image.Platform = null,
    format: image.Schema = .oci,
    context: Bytes = "",
    args: Vars = .empty,
    cache: bool = true,
    quiet: bool = false,
    network: Bytes = "pasta",
    policy: image.Policy = .missing,
    secrets: std.StringArrayHashMapUnmanaged(mounts_mod.SecretArg) = .empty,
    ssh: std.StringArrayHashMapUnmanaged(mounts_mod.SshArg) = .empty,
    cache_from: std.ArrayList(mounts_mod.CacheRef) = .empty,
    cache_to: ?mounts_mod.CacheRef = null,

    fn parse(init: std.process.Init, args: []const Bytes) !Opt {
        var opt: Opt = .{ .quiet = @import("cli.zig").silent(init) };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (try Options.value(args, &i, "--tag") orelse try Options.value(args, &i, "-t")) |v| {
                if (opt.tag != null) return error.MultipleBuildTags;
                opt.tag = v;
            } else if (try Options.value(args, &i, "--file") orelse try Options.value(args, &i, "-f")) |v| {
                opt.file = v;
            } else if (try Options.value(args, &i, "--target")) |v| {
                opt.target = v;
            } else if (try Options.value(args, &i, "--platform")) |v| {
                opt.platform = try image.Platform.parse(v);
            } else if (try Options.value(args, &i, "--format")) |v| {
                opt.format = std.meta.stringToEnum(image.Schema, v) orelse return error.InvalidImageFormat;
            } else if (try Options.value(args, &i, "--network")) |v| {
                if (!eq(v, "none") and !eq(v, "pasta")) return error.InvalidBuildNetwork;
                opt.network = v;
            } else if (try Options.value(args, &i, "--build-arg")) |v| {
                const pair = mem.cutScalar(u8, v, '=');
                const name = if (pair) |p| p[0] else v;
                if (!syntax.nameValid(name)) return error.InvalidBuildArg;
                const value = if (pair) |p| p[1] else init.environ_map.get(name) orelse return error.BuildArgNotSet;
                try opt.args.put(init.arena.allocator(), name, value);
            } else if (try Options.value(args, &i, "--secret")) |v| {
                const sec = try mounts_mod.parseSecretFlag(v);
                try opt.secrets.put(init.arena.allocator(), sec.id, sec);
            } else if (try Options.value(args, &i, "--ssh")) |v| {
                const sh = try mounts_mod.parseSshFlag(v);
                try opt.ssh.put(init.arena.allocator(), sh.id, sh);
            } else if (try Options.value(args, &i, "--cache-from")) |v| {
                try opt.cache_from.append(init.arena.allocator(), try mounts_mod.parseCacheRef(v));
            } else if (try Options.value(args, &i, "--cache-to")) |v| {
                opt.cache_to = try mounts_mod.parseCacheRef(v);
            } else if (eq(arg, "--pull")) {
                opt.policy = .always;
            } else if (mem.cutPrefix(u8, arg, "--pull=")) |v| {
                opt.policy = std.meta.stringToEnum(image.Policy, v) orelse return error.InvalidPullPolicy;
            } else if (eq(arg, "--no-cache")) {
                opt.cache = false;
            } else if (eq(arg, "--quiet") or eq(arg, "-q")) {
                opt.quiet = true;
            } else if (mem.startsWith(u8, arg, "-") or opt.context.len != 0) return error.Usage else opt.context = arg;
        }
        if (opt.tag == null or opt.context.len == 0) return error.Usage;
        return opt;
    }
};

const Stage = struct {
    name: ?Bytes,
    img: image.Image,
    args: Vars = .empty,
    inherited_cmd: bool = true,
    stage_keys: std.ArrayList(Bytes) = .empty,

    fn variables(self: Stage, arena: mem.Allocator) !Vars {
        var vars = try self.args.clone(arena);
        try syntax.importEnv(arena, &vars, self.img.defaults.Env orelse &.{});
        return vars;
    }
};

const ResolvedMount = struct {
    spec: mounts_mod.Spec,
    secret_bytes: ?Bytes = null,
    ssh_path: ?Bytes = null,
    bind_img: ?image.Image = null,
    bind_sub_rel: ?Bytes = null,
    bind_ctx_resolved: ?Bytes = null,
    bind_ctx_desc: ?image.Descriptor = null,
};

const Source = struct { plan: Context.Plan, from: ?image.Image = null, link: bool = false };

init: std.process.Init,
store: *image.Store,
dir: Dir,
context: Dir,
filter: Context.Filter,
opt: Opt,
arena: mem.Allocator,
stages: std.ArrayList(Stage) = .empty,
global: Vars = .empty,
hits: usize = 0,
steps: usize = 0,
remote_caches: std.ArrayList(cache.RemoteCache) = .empty,
cache_keys: std.ArrayList(Bytes) = .empty,
final_stage_keys: []const Bytes = &.{},

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const opt = try Opt.parse(init, args);
    const tag = try Reference.parse(arena, opt.tag.?);
    if (mem.startsWith(u8, tag.selector, "sha256:")) return error.BuildTagRequired;
    const context = try Dir.cwd().openDir(io, opt.context, .{ .iterate = true });
    defer context.close(io);
    const recipe = if (opt.file) |f| try Dir.cwd().realPathFileAlloc(io, f, arena) else context.realPathFileAlloc(io, "Containerfile", arena) catch |err| switch (err) {
        error.FileNotFound => context.realPathFileAlloc(io, "Dockerfile", arena) catch return error.ContainerfileNotFound,
        else => return err,
    };
    const directory = try context.realPathFileAlloc(io, ".", arena);
    const inside = mem.cutPrefix(u8, recipe, try arena.print("{s}/", .{directory}));
    if (inside == null and opt.file == null) return error.ContainerfileOutsideContext;
    const text = try files.readRegular(init, .cwd(), recipe, 1024 * 1024);
    const rows = try syntax.parse(arena, text);
    const filter = try Context.Filter.load(init, context, inside orelse "Containerfile");
    var store = try image.Store.open(init, "local/build", .never);
    defer store.close();
    store.target = null;
    var verified: image.Store.Verified = .empty;
    store.verified = &verified;
    const dir = try cache.open(&store);
    defer dir.close(io);
    var builder = Builder{ .init = init, .store = &store, .dir = dir, .context = context, .filter = filter, .opt = opt, .arena = arena };
    for (opt.cache_from.items) |cf| {
        if (try cache.pullRemote(init, &store, cf.ref)) |rc| {
            try builder.remote_caches.append(arena, rc);
        }
    }
    var result = try builder.build(rows);
    if (opt.format == .docker) result = try store.assembleFormat(result.config, result.layers, .docker);
    try unpacked.verify(&store, result);
    if (opt.cache_to) |ct| {
        const push_keys = if (ct.mode == .max) builder.cache_keys.items else builder.final_stage_keys;
        try cache.pushRemote(init, &store, dir, ct.ref, push_keys);
    }
    try store.tag(tag, result.digest);
    if (!opt.quiet) std.debug.print("Built {s} ({d}/{d} cached)\n", .{ try tag.canonical(arena), builder.hits, builder.steps });
    return files.stdout(init, "{s}\n", .{result.digest});
}

fn find(self: *Builder, name: Bytes) ?usize {
    if (std.fmt.parseInt(usize, name, 10)) |index| {
        if (index < self.stages.items.len) return index;
    } else |_| {}
    for (self.stages.items, 0..) |stage, i| if (stage.name != null and std.ascii.eqlIgnoreCase(stage.name.?, name)) return i;
    return null;
}

fn build(self: *Builder, lines: []const syntax.Line) !image.Image {
    for (lines) |line| {
        if (line.op == .FROM) {
            if (self.opt.target) |target| if (self.find(target) != null) break;
            try self.from(line.value);
        } else if (line.op == .ARG) {
            try self.argument(line.value);
        } else {
            if (self.stages.items.len == 0) return error.FromRequired;
            self.step(line) catch |err| {
                std.debug.print("zctr: {t} failed at line {d}\n", .{ line.op, line.number });
                return err;
            };
        }
    }
    if (self.stages.items.len == 0) return error.FromRequired;
    const final_idx = if (self.opt.target) |target| (self.find(target) orelse return error.UnknownBuildTarget) else self.stages.items.len - 1;
    self.final_stage_keys = self.stages.items[final_idx].stage_keys.items;
    return self.stages.items[final_idx].img;
}

fn builtinArg(arena: mem.Allocator, name: Bytes, target: image.Platform) !?Bytes {
    if (eq(name, "BUILDOS") or eq(name, "TARGETOS")) return "linux";
    if (eq(name, "BUILDARCH")) return image.arch;
    if (eq(name, "BUILDPLATFORM")) return try arena.print("linux/{s}", .{image.arch});
    if (eq(name, "TARGETARCH")) return target.architecture;
    if (eq(name, "TARGETVARIANT")) return target.variant orelse "";
    if (eq(name, "TARGETPLATFORM")) return if (target.variant) |v|
        try arena.print("linux/{s}/{s}", .{ target.architecture, v })
    else
        try arena.print("linux/{s}", .{target.architecture});
    return null;
}

fn from(self: *Builder, value: Bytes) !void {
    if (self.stages.items.len >= 64) return error.TooManyStages;
    var raw = value;
    var selected_platform = self.opt.platform;
    if (mem.startsWith(u8, raw, "--")) {
        const pair = syntax.first(raw);
        const flag = mem.cutPrefix(u8, pair[0], "--platform=") orelse return error.InvalidFrom;
        var pre = try self.global.clone(self.arena);
        const default_target = self.opt.platform orelse image.Platform{};
        inline for (.{ "BUILDPLATFORM", "BUILDOS", "BUILDARCH", "TARGETPLATFORM", "TARGETOS", "TARGETARCH", "TARGETVARIANT" }) |k| {
            if (!pre.contains(k)) try pre.put(self.arena, k, (try builtinArg(self.arena, k, default_target)).?);
        }
        selected_platform = try image.Platform.parse(try syntax.expand(self.arena, pre, flag));
        raw = pair[1];
    }
    const args = try syntax.words(self.arena, self.global, raw);
    if (args.len != 1 and !(args.len == 3 and std.ascii.eqlIgnoreCase(args[1], "AS"))) return error.InvalidFrom;
    const name = if (args.len == 3) args[2] else null;
    if (name) |n| if (!Runtime.validName(n) or std.ascii.isDigit(n[0]) or self.find(n) != null) return error.InvalidStageName;
    if (!self.opt.quiet) std.debug.print("Stage {d} FROM\n", .{self.stages.items.len});
    const target = selected_platform orelse image.Platform{};
    var inherited: Vars = .empty;
    const base = if (self.find(args[0])) |index| blk: {
        const stage = self.stages.items[index];
        if (selected_platform) |p| if (!stage.img.platform.matches(p)) return error.NoMatchingPlatform;
        inherited = try stage.args.clone(self.arena);
        break :blk stage.img;
    } else if (eq(args[0], "scratch")) try self.store.emptyScratch(target) else blk: {
        var upstream = try image.Store.open(self.init, args[0], self.opt.policy);
        defer upstream.close();
        upstream.target = target;
        upstream.publish_reference = false;
        upstream.quiet = self.opt.quiet;
        upstream.verified = self.store.verified;
        break :blk try upstream.resolve();
    };
    try self.stages.append(self.arena, .{ .name = name, .img = base, .args = inherited });
}

fn argument(self: *Builder, value: Bytes) !void {
    const pair = mem.cutScalar(u8, value, '=');
    const name = if (pair) |p| p[0] else value;
    if (!syntax.nameValid(name)) return error.InvalidBuildArg;
    const stage = if (self.stages.items.len > 0) &self.stages.items[self.stages.items.len - 1] else null;
    const vars = if (stage) |s| try s.variables(self.arena) else self.global;
    const target = if (stage) |s| &s.args else &self.global;
    const plat = if (stage) |s| s.img.platform else (self.opt.platform orelse image.Platform{});
    const auto = try builtinArg(self.arena, name, plat);
    const v = self.opt.args.get(name) orelse if (pair) |p| try syntax.expand(self.arena, vars, p[1]) else target.get(name) orelse self.global.get(name) orelse auto orelse "";
    try target.put(self.arena, name, v);
}

fn copyPlan(self: *Builder, stage: Stage, vars: Vars, line: syntax.Line) !Source {
    var raw = line.value;
    var from_image: ?image.Image = null;
    var owner: ?@import("pack.zig").Owner = null;
    var mode: ?u16 = null;
    var link = false;
    while (mem.startsWith(u8, raw, "--")) {
        const pair = syntax.first(raw);
        raw = pair[1];
        if (eq(pair[0], "--link")) {
            link = true;
        } else if (mem.cutPrefix(u8, pair[0], "--from=")) |raw_name| {
            if (line.op != .COPY or from_image != null) return error.InvalidCopySource;
            const name = try syntax.expand(self.arena, vars, raw_name);
            if (self.find(name)) |index| {
                if (index + 1 == self.stages.items.len) return error.CircularBuildStage;
                from_image = self.stages.items[index].img;
            } else {
                if (std.fmt.parseInt(usize, name, 10) catch null != null) return error.UnknownCopyStage;
                var ext = try image.Store.open(self.init, name, self.opt.policy);
                defer ext.close();
                ext.target = stage.img.platform;
                ext.publish_reference = false;
                ext.quiet = self.opt.quiet;
                ext.verified = self.store.verified;
                from_image = try ext.resolve();
            }
        } else if (mem.cutPrefix(u8, pair[0], "--chmod=")) |v| {
            mode = std.fmt.parseInt(u9, try syntax.expand(self.arena, vars, v), 8) catch return error.InvalidFileMode;
        } else if (mem.cutPrefix(u8, pair[0], "--chown=")) |v| {
            const val = try syntax.expand(self.arena, vars, v);
            const ids = mem.cutScalar(u8, val, ':');
            const uid = std.fmt.parseInt(u32, if (ids) |p| p[0] else val, 10) catch return error.NumericBuildOwnerRequired;
            const gid = if (ids) |p| std.fmt.parseInt(u32, p[1], 10) catch return error.NumericBuildOwnerRequired else uid;
            owner = .{ .uid = uid, .gid = gid };
        } else return error.UnsupportedCopyOption;
    }
    const paths = try syntax.paths(self.arena, vars, raw);
    if (paths.len < 2) return error.CopyDestinationRequired;
    const dest = paths[paths.len - 1];
    const absolute = try syntax.path(self.arena, config.cwd(stage.img.defaults), dest);
    const directory = eq(dest, ".") or mem.endsWith(u8, dest, "/") or mem.endsWith(u8, dest, "/.");
    if (!directory and paths.len > 2) return error.CopyRequiresDirectory;
    if (line.op == .ADD) for (paths[0 .. paths.len - 1]) |src| {
        for ([_]Bytes{ ".tar", ".tgz", ".tar.gz", ".tar.xz", ".tar.bz2", ".tar.zst" }) |suffix| if (mem.endsWith(u8, src, suffix)) return error.AddArchiveUnsupported;
    };
    return .{ .plan = .{ .sources = paths[0 .. paths.len - 1], .dest = absolute, .directory = directory, .owner = owner, .mode = mode }, .from = from_image, .link = link };
}

fn localLayer(self: *Builder, plan: Context.Plan) !image.Descriptor {
    const file = try self.store.temporary();
    defer file.close(self.init.io);
    var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer temp.deinit();
    var init = self.init;
    init.arena = &temp;
    try Context.archive(init, self.context, self.filter, plan, .{}, file);
    return self.store.putFile(root.mime, file, image.max_compressed);
}

fn step(self: *Builder, line: syntax.Line) !void {
    const arena = self.arena;
    const stage = &self.stages.items[self.stages.items.len - 1];
    const base = stage.img;
    const vars = try stage.variables(arena);
    var defaults = base.defaults;
    var desc: ?image.Descriptor = null;
    var source: ?Source = null;
    var run_opts: ?mounts_mod.RunOpts = null;
    var resolved_mounts = std.ArrayList(ResolvedMount).empty;
    var mount_hashes = std.ArrayList(Bytes).empty;
    var secret_payloads = std.ArrayList(root.SecretPayload).empty;
    var run_mounts = std.ArrayList(mounts_mod.Spec).empty;
    var run_locks = std.ArrayList(io_std.File).empty;
    defer for (run_locks.items) |lf| lf.close(self.init.io);
    var temp_dirs = std.ArrayList(Bytes).empty;
    defer for (temp_dirs.items) |td| {
        Dir.cwd().deleteTree(self.init.io, td) catch {};
    };
    var extra_env: syntax.Vars = .empty;

    if (line.op == .COPY or line.op == .ADD) {
        source = try self.copyPlan(stage.*, vars, line);
        if (!source.?.link) try root.destination(self.init, self.store, base, &source.?.plan);
        if (source.?.from == null) desc = try self.localLayer(source.?.plan);
    } else if (line.op == .RUN and mem.startsWith(u8, line.value, "--")) {
        run_opts = try mounts_mod.parseRun(arena, line.value);
        try self.resolveRunInputs(stage.*, run_opts.?, &resolved_mounts, &mount_hashes);
    }
    const inputs = if (desc) |d| d.digest else if (source) |src| try cache.key(arena, .{ .from = src.from.?.manifest_digest, .plan = src.plan }) else if (mount_hashes.items.len > 0) try cache.key(arena, mount_hashes.items) else "";
    const key = try cache.key(arena, .{
        .parent = base.manifest_digest,
        .platform = base.platform,
        .op = line.op,
        .instruction = line.value,
        .input = inputs,
        .args = try syntax.env(arena, stage.args),
        .network = if (run_opts) |ro| (ro.network orelse self.opt.network) else self.opt.network,
        .inherited = stage.inherited_cmd,
    });
    const link_key: ?Bytes = if (source != null and source.?.link)
        try cache.key(arena, .{
            .kind = "copy-link-v1",
            .platform = base.platform,
            .op = line.op,
            .instruction = line.value,
            .input = inputs,
        })
    else
        null;
    self.steps += 1;
    try self.cache_keys.append(arena, key);
    try stage.stage_keys.append(arena, key);
    if (link_key) |lk| {
        try self.cache_keys.append(arena, lk);
        try stage.stage_keys.append(arena, lk);
    }
    const inherited_cmd = stage.inherited_cmd;
    if (line.op == .CMD) stage.inherited_cmd = false;
    var linked_hit = false;
    if (self.opt.cache) {
        if (try cache.get(self.init, self.dir, key)) |entry| {
            const img = try self.store.inspect(entry.digest);
            for (img.layers) |d| try self.store.ensureLayer(d);
            stage.img = img;
            self.hits += 1;
            if (!self.opt.quiet) std.debug.print("[{d}] {t} CACHED\n", .{ self.steps, line.op });
            return;
        }
        for (self.remote_caches.items) |*rc| {
            if (try rc.restore(self.init, self.store, self.dir, key)) |img| {
                stage.img = img;
                self.hits += 1;
                if (!self.opt.quiet) std.debug.print("[{d}] {t} CACHED (registry)\n", .{ self.steps, line.op });
                return;
            }
        }
        if (link_key) |lk| {
            if (try cache.get(self.init, self.dir, lk)) |entry| {
                const img = try self.store.inspect(entry.digest);
                if (img.layers.len == 1) {
                    try self.store.ensureLayer(img.layers[0]);
                    desc = img.layers[0];
                    linked_hit = true;
                    self.hits += 1;
                    if (!self.opt.quiet) std.debug.print("[{d}] {t} CACHED\n", .{ self.steps, line.op });
                }
            } else {
                for (self.remote_caches.items) |*rc| {
                    if (try rc.restore(self.init, self.store, self.dir, lk)) |img| {
                        if (img.layers.len == 1) {
                            try self.store.ensureLayer(img.layers[0]);
                            desc = img.layers[0];
                            linked_hit = true;
                            self.hits += 1;
                            if (!self.opt.quiet) std.debug.print("[{d}] {t} CACHED (registry)\n", .{ self.steps, line.op });
                            break;
                        }
                    }
                }
            }
        }
    }
    if (!linked_hit and !self.opt.quiet) std.debug.print("[{d}] {t}\n", .{ self.steps, line.op });
    switch (line.op) {
        .RUN => {
            if (!base.platform.matches(.{})) return error.ForeignBuildRunUnsupported;
            if (resolved_mounts.items.len > 0) {
                try self.materializeRunMounts(resolved_mounts.items, &run_mounts, &secret_payloads, &run_locks, &temp_dirs, &extra_env);
            }
            const cmd_text = if (run_opts) |ro| ro.command else line.value;
            const net_mode = if (run_opts) |ro| (ro.network orelse self.opt.network) else self.opt.network;
            const argv = try syntax.command(arena, defaults.Shell, cmd_text);
            if (argv.len == 0 or argv[0].len == 0) return error.MissingCommand;
            var env = vars;
            if (!env.contains("PATH")) try env.put(arena, "PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
            for (extra_env.keys(), extra_env.values()) |ek, ev| try env.put(arena, ek, ev);
            desc = try root.executeWithSecrets(self.init, self.store, base, .{
                .argv = argv,
                .env = try syntax.env(arena, env),
                .cwd = config.cwd(defaults),
                .user = defaults.User orelse "",
                .network = net_mode,
                .build_mounts = run_mounts.items,
            }, .run, secret_payloads.items);
        },
        .COPY, .ADD => if (!linked_hit) {
            if (source.?.from) |img| {
                desc = try root.execute(self.init, self.store, img, .{ .network = "none" }, .{ .copy = source.?.plan });
            }
        },
        .WORKDIR => {
            try config.apply(arena, &defaults, vars, line, inherited_cmd);
            desc = try root.execute(self.init, self.store, base, .{ .network = "none", .user = defaults.User orelse "" }, .{ .workdir = config.cwd(defaults) });
        },
        else => try config.apply(arena, &defaults, vars, line, inherited_cmd),
    }
    if (link_key) |lk| {
        if (!linked_hit) {
            if (desc) |d| {
                var scfg = (try self.store.emptyScratch(base.platform)).config;
                scfg.rootfs.diff_ids = &.{d.digest};
                const linked = try self.store.assemble(scfg, &.{d});
                try cache.put(self.init, self.dir, lk, linked.digest, "COPY --link", d.size);
            }
        }
    }
    var cfg = base.config;
    cfg.created = null;
    cfg.config = defaults;
    var layers = base.layers;
    if (desc) |d| {
        layers = try mem.concat(arena, image.Descriptor, &.{ layers, &.{d} });
        cfg.rootfs.diff_ids = try mem.concat(arena, Bytes, &.{ base.diff_ids, &.{d.digest} });
    }
    const row = image.History{ .created_by = try arena.print("zctr build {t}", .{line.op}), .empty_layer = if (desc == null) true else null };
    cfg.history = try mem.concat(arena, image.History, &.{ cfg.history orelse &.{}, &.{row} });
    stage.img = try self.store.assemble(cfg, layers);
    if (desc != null) try unpacked.verify(self.store, stage.img);
    try cache.put(self.init, self.dir, key, stage.img.digest, @tagName(line.op), if (desc) |d| d.size else 0);
}

fn resolveRunInputs(
    self: *Builder,
    stage: Stage,
    ro: mounts_mod.RunOpts,
    resolved: *std.ArrayList(ResolvedMount),
    mount_hashes: *std.ArrayList(Bytes),
) !void {
    const io = self.init.io;
    const arena = self.arena;
    for (ro.mounts) |m| {
        switch (m.kind) {
            .cache, .tmpfs => try resolved.append(arena, .{ .spec = m }),
            .secret => {
                const spec_arg = self.opt.secrets.get(m.id) orelse {
                    if (m.required) return error.MissingBuildSecret;
                    continue;
                };
                const bytes = if (spec_arg.src) |src_path|
                    files.readRegular(self.init, .cwd(), src_path, 1024 * 1024) catch |err| {
                        if (!m.required and err == error.FileNotFound) continue;
                        return err;
                    }
                else blk: {
                    const ename = spec_arg.env orelse spec_arg.id;
                    const ev = self.init.environ_map.get(ename) orelse {
                        if (!m.required) continue;
                        return error.MissingBuildSecret;
                    };
                    break :blk ev;
                };
                const h = Content.hash(try arena.print("secret\x00{s}\x00{s}", .{ m.id, bytes }));
                try mount_hashes.append(arena, try arena.dupe(u8, &h));
                try resolved.append(arena, .{ .spec = m, .secret_bytes = bytes });
            },
            .ssh => {
                const arg = self.opt.ssh.get(m.id);
                const sock = if (arg) |a| (a.socket orelse self.init.environ_map.get("SSH_AUTH_SOCK")) else null;
                const path = sock orelse {
                    if (m.required) return error.MissingSshAgent;
                    continue;
                };
                const st = Dir.cwd().statFile(io, path, .{}) catch |err| {
                    if (!m.required and err == error.FileNotFound) continue;
                    return err;
                };
                if (st.kind != .unix_domain_socket) return error.InvalidSshAgentSocket;
                const real_sock = try Dir.cwd().realPathFileAlloc(io, path, arena);
                try resolved.append(arena, .{ .spec = m, .ssh_path = real_sock });
            },
            .bind => {
                if (m.from) |from_name| {
                    const sub_rel = mem.trimStart(u8, m.sub_source orelse "/", "/");
                    var pit = mem.splitScalar(u8, sub_rel, '/');
                    while (pit.next()) |seg| {
                        if (eq(seg, "..")) return error.UnsafeBuildBindSource;
                    }
                    const src_img = if (self.find(from_name)) |idx| self.stages.items[idx].img else blk: {
                        var ext = try image.Store.open(self.init, from_name, self.opt.policy);
                        defer ext.close();
                        ext.target = stage.img.platform;
                        ext.publish_reference = false;
                        ext.quiet = self.opt.quiet;
                        ext.verified = self.store.verified;
                        break :blk try ext.resolve();
                    };
                    const h = Content.hash(try arena.print("bind-from\x00{s}\x00{s}", .{ src_img.manifest_digest, sub_rel }));
                    try mount_hashes.append(arena, try arena.dupe(u8, &h));
                    try resolved.append(arena, .{ .spec = m, .bind_img = src_img, .bind_sub_rel = sub_rel });
                } else {
                    const rel = mem.trimStart(u8, m.sub_source orelse ".", "/");
                    const clean_rel = if (rel.len == 0) "." else rel;
                    var pit = mem.splitScalar(u8, clean_rel, '/');
                    while (pit.next()) |seg| {
                        if (eq(seg, "..")) return error.UnsafeBuildBindSource;
                    }
                    const ctx_root = try self.context.realPathFileAlloc(io, ".", arena);
                    const full = try self.context.realPathFileAlloc(io, clean_rel, arena);
                    if (!eq(full, ctx_root) and !mem.startsWith(u8, full, try arena.print("{s}/", .{ctx_root}))) {
                        return error.UnsafeBuildBindSource;
                    }
                    const bind_desc = try self.localLayer(.{ .sources = &.{clean_rel}, .dest = "/entry", .directory = false });
                    try mount_hashes.append(arena, try arena.dupe(u8, bind_desc.digest));
                    try resolved.append(arena, .{ .spec = m, .bind_ctx_resolved = full, .bind_ctx_desc = bind_desc });
                }
            },
        }
    }
}

fn materializeRunMounts(
    self: *Builder,
    resolved: []const ResolvedMount,
    out_mounts: *std.ArrayList(mounts_mod.Spec),
    secret_payloads: *std.ArrayList(root.SecretPayload),
    locks: *std.ArrayList(io_std.File),
    temp_dirs: *std.ArrayList(Bytes),
    extra_env: *syntax.Vars,
) !void {
    const io = self.init.io;
    const arena = self.arena;
    for (resolved) |item| {
        var m = item.spec;
        switch (m.kind) {
            .cache => {
                const key_id = if (m.id.len > 0) m.id else m.target;
                const cd = try mounts_mod.cacheDir(self.init, try arena.print("{s}\x00{s}", .{ key_id, m.target }));
                if (m.sharing == .private) {
                    const tmp_name = try arena.print("priv-{s}", .{try files.nonce(self.init)});
                    const root_cache = try mounts_mod.cacheRoot(self.init);
                    defer root_cache.close(io);
                    const pdir = try files.private(io, root_cache, tmp_name);
                    defer pdir.close(io);
                    const ppath = try pdir.realPathFileAlloc(io, ".", arena);
                    cd.dir.close(io);
                    try temp_dirs.append(arena, ppath);
                    m.source = ppath;
                } else {
                    const lock_file = try cd.dir.createFile(io, ".zctr.lock", .{ .truncate = false, .permissions = .fromMode(0o600) });
                    try lock_file.lock(io, if (m.sharing == .locked) .exclusive else .shared);
                    try locks.append(arena, lock_file);
                    cd.dir.close(io);
                    m.source = cd.path;
                }
                try out_mounts.append(arena, m);
            },
            .secret => {
                const idx = out_mounts.items.len;
                try out_mounts.append(arena, m);
                try secret_payloads.append(arena, .{ .target_idx = idx, .data = item.secret_bytes.? });
            },
            .ssh => {
                m.source = item.ssh_path.?;
                m.read_only = false;
                try extra_env.put(arena, "SSH_AUTH_SOCK", m.target);
                try out_mounts.append(arena, m);
            },
            .tmpfs => try out_mounts.append(arena, m),
            .bind => {
                if (item.bind_img) |src_img| {
                    const sub_rel = item.bind_sub_rel.?;
                    const root_cache = try mounts_mod.cacheRoot(self.init);
                    defer root_cache.close(io);
                    const stage_name = try arena.print("bind-{s}", .{try files.nonce(self.init)});
                    const bdir = try files.private(io, root_cache, stage_name);
                    defer bdir.close(io);
                    const bpath = try bdir.realPathFileAlloc(io, ".", arena);
                    try temp_dirs.append(arena, bpath);
                    const bdesc = try root.execute(self.init, self.store, src_img, .{ .network = "none" }, .{
                        .copy = .{ .sources = &.{if (sub_rel.len == 0) "." else sub_rel}, .dest = "/entry", .directory = false },
                    });
                    const bfile = try self.store.dir.openFile(io, try self.store.blobPath(bdesc.digest), .{ .follow_symlinks = false });
                    defer bfile.close(io);
                    const owners_fd = std.os.linux.memfd_create("zctr-bind-own", std.os.linux.MFD.CLOEXEC);
                    if (std.os.linux.errno(owners_fd) != .SUCCESS) return error.ProcessConfigUnavailable;
                    const owners_file = io_std.File{ .handle = @intCast(owners_fd), .flags = .{ .nonblocking = false } };
                    defer owners_file.close(io);
                    _ = try @import("layer.zig").extract(io, bdir, bfile, owners_file);
                    const st = try @import("tree.zig").stat(bdir, "entry");
                    m.file = st.mode & 0o170000 == 0o100000;
                    m.source = try arena.print("{s}/entry", .{bpath});
                } else if (m.read_only) {
                    const full = item.bind_ctx_resolved.?;
                    const st = try @import("tree.zig").stat(.cwd(), full);
                    m.file = st.mode & 0o170000 == 0o100000;
                    m.source = full;
                } else {
                    const root_cache = try mounts_mod.cacheRoot(self.init);
                    defer root_cache.close(io);
                    const stage_name = try arena.print("bindrw-{s}", .{try files.nonce(self.init)});
                    const bdir = try files.private(io, root_cache, stage_name);
                    defer bdir.close(io);
                    const bpath = try bdir.realPathFileAlloc(io, ".", arena);
                    try temp_dirs.append(arena, bpath);
                    const bdesc = item.bind_ctx_desc.?;
                    const bfile = try self.store.dir.openFile(io, try self.store.blobPath(bdesc.digest), .{ .follow_symlinks = false });
                    defer bfile.close(io);
                    const owners_fd = std.os.linux.memfd_create("zctr-bind-own", std.os.linux.MFD.CLOEXEC);
                    if (std.os.linux.errno(owners_fd) != .SUCCESS) return error.ProcessConfigUnavailable;
                    const owners_file = io_std.File{ .handle = @intCast(owners_fd), .flags = .{ .nonblocking = false } };
                    defer owners_file.close(io);
                    _ = try @import("layer.zig").extract(io, bdir, bfile, owners_file);
                    const st = try @import("tree.zig").stat(bdir, "entry");
                    m.file = st.mode & 0o170000 == 0o100000;
                    m.source = try arena.print("{s}/entry", .{bpath});
                }
                try out_mounts.append(arena, m);
            },
        }
    }
}
