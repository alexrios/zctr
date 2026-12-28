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

    fn variables(self: Stage, arena: mem.Allocator) !Vars {
        var vars = try self.args.clone(arena);
        try syntax.importEnv(arena, &vars, self.img.defaults.Env orelse &.{});
        return vars;
    }
};

const Source = struct { plan: Context.Plan, from: ?image.Image = null };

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
    var result = try builder.build(rows);
    if (opt.format == .docker) result = try store.assembleFormat(result.config, result.layers, .docker);
    try unpacked.verify(&store, result);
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
    if (self.opt.target) |target| if (self.find(target) == null) return error.UnknownBuildTarget;
    return self.stages.items[self.stages.items.len - 1].img;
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
    while (mem.startsWith(u8, raw, "--")) {
        const pair = syntax.first(raw);
        raw = pair[1];
        if (mem.cutPrefix(u8, pair[0], "--from=")) |raw_name| {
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
    return .{ .plan = .{ .sources = paths[0 .. paths.len - 1], .dest = absolute, .directory = directory, .owner = owner, .mode = mode }, .from = from_image };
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
    if (line.op == .COPY or line.op == .ADD) {
        source = try self.copyPlan(stage.*, vars, line);
        try root.destination(self.init, self.store, base, &source.?.plan);
        if (source.?.from == null) desc = try self.localLayer(source.?.plan);
    }
    const inputs = if (desc) |d| d.digest else if (source) |src| try cache.key(arena, .{ .from = src.from.?.manifest_digest, .plan = src.plan }) else "";
    const key = try cache.key(arena, .{
        .parent = base.manifest_digest,
        .platform = base.platform,
        .op = line.op,
        .instruction = line.value,
        .input = inputs,
        .args = try syntax.env(arena, stage.args),
        .network = self.opt.network,
        .inherited = stage.inherited_cmd,
    });
    self.steps += 1;
    const inherited_cmd = stage.inherited_cmd;
    if (line.op == .CMD) stage.inherited_cmd = false;
    if (self.opt.cache) if (try cache.get(self.init, self.dir, key)) |entry| {
        const img = try self.store.inspect(entry.digest);
        for (img.layers) |d| try self.store.ensureLayer(d);
        stage.img = img;
        self.hits += 1;
        if (!self.opt.quiet) std.debug.print("[{d}] {t} CACHED\n", .{ self.steps, line.op });
        return;
    };
    if (!self.opt.quiet) std.debug.print("[{d}] {t}\n", .{ self.steps, line.op });
    switch (line.op) {
        .RUN => {
            if (mem.startsWith(u8, line.value, "--")) return error.UnsupportedRunOption;
            if (!base.platform.matches(.{})) return error.ForeignBuildRunUnsupported;
            const argv = try syntax.command(arena, defaults.Shell, line.value);
            if (argv.len == 0 or argv[0].len == 0) return error.MissingCommand;
            var env = vars;
            if (!env.contains("PATH")) try env.put(arena, "PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
            desc = try root.execute(self.init, self.store, base, .{
                .argv = argv,
                .env = try syntax.env(arena, env),
                .cwd = config.cwd(defaults),
                .user = defaults.User orelse "",
                .network = self.opt.network,
            }, .run);
        },
        .COPY, .ADD => if (source.?.from) |img| {
            desc = try root.execute(self.init, self.store, img, .{ .network = "none" }, .{ .copy = source.?.plan });
        },
        .WORKDIR => {
            try config.apply(arena, &defaults, vars, line, inherited_cmd);
            desc = try root.execute(self.init, self.store, base, .{ .network = "none", .user = defaults.User orelse "" }, .{ .workdir = config.cwd(defaults) });
        },
        else => try config.apply(arena, &defaults, vars, line, inherited_cmd),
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
