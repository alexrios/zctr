//! Produce an ordered OCI layer from selected paths without first copying
//! the entire build context. Paths are opened relative to pinned directories.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const Tree = @import("tree.zig");
const Pack = @import("pack.zig");
const syntax = @import("buildsyntax.zig");
const layer = @import("layer.zig");
const eq = @import("options.zig").eq;
const Context = @This();

extern "c" fn fnmatch(pattern: [*:0]const u8, name: [*:0]const u8, flags: c_int) c_int;

pub const Plan = struct {
    sources: []const Bytes,
    dest: Bytes,
    directory: bool,
    owner: ?Pack.Owner = null,
    mode: ?u16 = null,
};

const Rule = struct { pattern: Bytes, exclude: bool };

pub const Filter = struct {
    file: Bytes = "",
    rules: []const Rule = &.{},
    negated: bool = false,
    storage: []const Bytes = &.{},

    pub fn load(init: std.process.Init, dir: Dir, recipe: Bytes) !Filter {
        const arena = init.arena.allocator();
        const files = @import("files.zig");
        const data = files.readRegular(init, dir, ".dockerignore", 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        if (mem.findScalar(u8, data, 0) != null) return error.InvalidDockerignore;
        var filter = try parse(arena, recipe, data);
        const path = try dir.realPathFileAlloc(init.io, ".", arena);
        if (eq(path, "/")) return error.HostRootForbidden;
        const prefix = try arena.print("{s}/", .{path});
        var storage: std.ArrayList(Bytes) = .empty;
        for ([_]Bytes{ try @import("image.zig").cachePath(init), try files.base(init, .config), try files.base(init, .data), try files.base(init, .runtime) }) |root| {
            const resolved = Dir.cwd().realPathFileAlloc(init.io, root, arena) catch |err| switch (err) {
                error.FileNotFound => root,
                else => return err,
            };
            if (eq(path, resolved) or mem.startsWith(u8, path, try arena.print("{s}/", .{resolved}))) return error.EngineStorageBuildForbidden;
            if (mem.cutPrefix(u8, resolved, prefix)) |rel| try storage.append(arena, rel);
        }
        filter.storage = storage.items;
        return filter;
    }

    fn parse(arena: mem.Allocator, recipe: Bytes, data: Bytes) !Filter {
        var rules: std.ArrayList(Rule) = .empty;
        var lines = mem.tokenizeScalar(u8, data, '\n');
        var negated = false;
        while (lines.next()) |line| {
            var pattern = syntax.trim(line);
            if (pattern.len == 0 or pattern[0] == '#' or eq(pattern, ".")) continue;
            const exclude = pattern[0] != '!';
            if (!exclude) {
                negated = true;
                pattern = syntax.trim(pattern[1..]);
            }
            pattern = mem.trim(u8, mem.cutPrefix(u8, pattern, "./") orelse pattern, "/");
            if (pattern.len == 0 or pattern.len >= Dir.max_path_bytes or rules.items.len >= 4096) return error.InvalidDockerignore;
            try rules.append(arena, .{ .pattern = pattern, .exclude = exclude });
        }
        return .{ .file = recipe, .rules = rules.items, .negated = negated };
    }

    fn protected(self: Filter, path: Bytes) bool {
        if (eq(path, self.file) or eq(path, ".dockerignore")) return true;
        for (self.storage) |part| if (eq(part, path) or (path.len > part.len and path[part.len] == '/' and mem.startsWith(u8, path, part))) return true;
        var parts = mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| if (eq(part, ".git")) return true;
        return false;
    }

    fn ignored(self: Filter, path: Bytes) bool {
        var result = false;
        for (self.rules) |r| {
            var candidate = path;
            while (candidate.len != 0) {
                if (glob(r.pattern, candidate)) {
                    result = r.exclude;
                    break;
                }
                candidate = std.fs.path.dirname(candidate) orelse break;
            }
        }
        return result;
    }
};

fn segment(pattern: Bytes, name: Bytes) bool {
    if (mem.findAny(u8, pattern, "*?[\\") == null) return eq(pattern, name);
    const p = std.posix.toPosixPath(pattern) catch return false;
    const n = std.posix.toPosixPath(name) catch return false;
    return fnmatch(&p, &n, 0) == 0;
}

fn next(input: *Bytes) Bytes {
    if (mem.cutScalar(u8, input.*, '/')) |p| {
        input.* = p[1];
        return p[0];
    }
    const old = input.*;
    input.* = "";
    return old;
}

// Match ** across directories and delegate component globs to libc.
fn glob(pattern: Bytes, path: Bytes) bool {
    var p = pattern;
    var remaining = path;
    var star: ?Bytes = null;
    var backup: Bytes = "";
    while (remaining.len > 0) {
        const want = next(&p);
        if (eq(want, "**")) {
            star = p;
            backup = remaining;
            if (p.len == 0) return true;
            continue;
        }
        if (segment(want, next(&remaining))) continue;
        p = star orelse return false;
        if (backup.len == 0) return false;
        _ = next(&backup);
        remaining = backup;
    }
    while (p.len != 0) if (!eq(next(&p), "**")) return false;
    return true;
}

io: Io,
writer: *Pack,
filter: ?Filter,
remaining: usize = 500000,
path_bytes: usize = 64 * 1024 * 1024,
entries: std.StringHashMapUnmanaged(void) = .empty,
arena: mem.Allocator,

fn less(_: void, a: Bytes, b: Bytes) bool {
    return mem.lessThan(u8, a, b);
}

fn names(self: *Context, allocator: mem.Allocator, dir: Dir) ![]Bytes {
    var list: std.ArrayList(Bytes) = .empty;
    var it = dir.iterate();
    while (try it.next(self.io)) |item| {
        if (self.remaining == 0 or item.name.len > self.path_bytes) return error.BuildContextLimit;
        self.remaining -= 1;
        self.path_bytes -= item.name.len;
        try list.append(allocator, try allocator.dupe(u8, item.name));
    }
    mem.sortUnstable(Bytes, list.items, {}, less);
    return list.items;
}

fn visit(self: *Context, dir: Dir, name: Bytes, source: Bytes, dest: Bytes, depth: usize) anyerror!void {
    if (depth > 128 or dest.len >= Dir.max_path_bytes or source.len >= Dir.max_path_bytes) return error.BuildContextLimit;
    if (self.filter) |filter| if (filter.protected(source)) return;
    const st = try Tree.stat(dir, name);
    const folder = st.mode & 0o170000 == 0o040000;
    const ignore = if (self.filter) |filter| filter.ignored(source) else false;
    if (ignore and (!folder or !self.filter.?.negated)) return;
    if (!ignore and dest.len > 0) {
        if (dest.len > self.path_bytes) return error.BuildContextLimit;
        self.path_bytes -= dest.len;
        var parts = mem.tokenizeScalar(u8, dest, '/');
        while (parts.next()) |part| if (mem.startsWith(u8, part, ".wh.")) return error.ReservedWhiteoutName;
        if ((try self.entries.getOrPut(self.arena, try self.arena.dupe(u8, dest))).found_existing) return error.DuplicateCopyDestination;
        try self.writer.add(dir, name, dest, st);
    }
    if (folder) {
        const child = try dir.openDir(self.io, name, .{ .follow_symlinks = false, .iterate = true });
        defer child.close(self.io);
        var temp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer temp.deinit();
        const alloc = temp.allocator();
        for (try self.names(alloc, child)) |next_name| {
            const src = try std.fs.path.join(alloc, &.{ source, next_name });
            const out = try std.fs.path.join(alloc, &.{ dest, next_name });
            try self.visit(child, next_name, src, out, depth + 1);
        }
    }
}

fn include(self: *Context, root: Dir, plan: Plan, raw: Bytes) !void {
    var path = mem.trimEnd(u8, raw, "/");
    while (mem.cutPrefix(u8, path, "./")) |p| path = p;
    if (self.filter != null and (std.fs.path.isAbsolute(raw) or mem.find(u8, raw, "://") != null)) return error.OnlyRelativeLocalSources;
    if (self.filter == null) path = mem.trimStart(u8, path, "/");
    if (eq(path, ".") or path.len == 0) {
        if (raw.len == 0) return error.InvalidBuildSource;
        try self.visit(root, ".", "", plan.dest[1..], 0);
        return;
    }
    var parts = mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (eq(part, ".") or eq(part, "..") or part.len == 0) return error.InvalidBuildSource;
    const parent = std.fs.path.dirname(path) orelse "";
    const basename = std.fs.path.basename(path);
    const dir = try layer.openPath(self.io, root, parent, false);
    defer dir.close(self.io);
    const wild = mem.findAny(u8, basename, "*?[") != null;
    const matches = if (wild) try self.names(self.arena, dir) else try self.arena.dupe(Bytes, &.{basename});
    const count = self.entries.count();
    for (matches) |name| {
        if (wild and !segment(basename, name)) continue;
        const full = try std.fs.path.join(self.arena, &.{ parent, name });
        const st = try Tree.stat(dir, name);
        const out = if ((plan.directory or wild) and st.mode & 0o170000 != 0o040000) try std.fs.path.join(self.arena, &.{ plan.dest[1..], name }) else plan.dest[1..];
        try self.visit(dir, name, full, out, 0);
    }
    if (count == self.entries.count()) return error.BuildSourceMissingOrExcluded;
}

pub fn archive(init: std.process.Init, root: Dir, filter: ?Filter, plan: Plan, spec: @import("options.zig").Spec, tar: Io.File) !void {
    try @import("files.zig").absolute(plan.dest);
    var writer = try Pack.open(init, spec, tar);
    defer writer.close();
    writer.mode = plan.mode;
    writer.owner = plan.owner orelse if (filter != null) Pack.Owner{} else null;
    writer.host_context = filter != null;
    var ctx = Context{ .io = init.io, .writer = &writer, .filter = filter, .arena = init.arena.allocator() };
    for (plan.sources) |source| try ctx.include(root, plan, source);
    try writer.finish();
}

test "dockerignore directory exclusions and recursive globs with negation" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const f = try Filter.parse(temp.allocator(), "Containerfile", "**/*.secret\nbuild/\n!build/allowed.txt\n");
    try std.testing.expect(f.ignored("x.secret") and f.ignored("a/b/c.secret"));
    try std.testing.expect(f.ignored("build/hidden") and !f.ignored("build/allowed.txt"));
    try std.testing.expect(!f.ignored("a/build/hidden"));
    try std.testing.expect(f.protected("Containerfile") and f.protected("a/.git/config"));
}
