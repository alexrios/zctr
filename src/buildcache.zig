//! Build records pin intermediate manifests without creating image tags.
//! Builds hold the shared image-store lock. Pruning takes it exclusively.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Store = @import("image.zig").Store;
const files = @import("files.zig");
const Content = @import("content.zig");
const Bytes = []const u8;
const eq = @import("options.zig").eq;
const subdir = "build-v1";
const Record = struct {
    key: Bytes,
    digest: Bytes,
    instruction: Bytes,
    created_at_ms: i64,
    layer_bytes: u64,
};

pub fn open(store: *Store) !Dir {
    return files.private(store.io, store.dir, subdir);
}

pub fn key(arena: std.mem.Allocator, input: anytype) !Bytes {
    const text = try std.json.Stringify.valueAlloc(arena, input, .{});
    const hash = Content.hash(text);
    return arena.dupe(u8, hash[7..]);
}

pub fn get(init: std.process.Init, dir: Dir, id: Bytes) !?Record {
    if (!Content.validKey(id)) return error.InvalidCacheKey;
    const record = files.read(init, dir, id, Record) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (!eq(id, record.key)) return error.InvalidCacheKey;
    try Content.validate(record.digest);
    return record;
}

pub fn put(init: std.process.Init, dir: Dir, id: Bytes, digest: Bytes, instruction: Bytes, size: u64) !void {
    try files.write(init, dir, id, Record{ .key = id, .digest = digest, .instruction = instruction, .layer_bytes = size, .created_at_ms = files.now(init.io) });
}

pub fn retain(store: *Store, roots: *std.StringHashMap(void)) !void {
    const dir = store.dir.openDir(store.io, subdir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(store.io);
    try files.checkPrivate(dir);
    var it = dir.iterate();
    while (try it.next(store.io)) |item| {
        if (item.kind != .file or !Content.validKey(item.name)) continue;
        const data = try dir.readFileAlloc(store.io, item.name, store.arena, .limited(4096));
        const record = try std.json.parseFromSliceLeaky(Record, store.arena, data, .{});
        if (!eq(record.key, item.name)) return error.InvalidCacheKey;
        try Content.validate(record.digest);
        try roots.put(record.digest, {});
    }
}

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len >= 1) {
        const work = @import("workbuild.zig");
        if (eq(args[0], "from")) return work.from(init, args[1..]);
        if (eq(args[0], "config")) return work.config(init, args[1..]);
        if (eq(args[0], "copy") or eq(args[0], "add")) return work.copy(init, args[1..], eq(args[0], "add"));
        if (eq(args[0], "run")) return work.runStep(init, args[1..]);
    }
    if (args.len < 1 or args.len > 2) return error.Usage;
    const prune = eq(args[0], "prune");
    const json = args.len == 2 and eq(args[1], "--json");
    if (!prune and !eq(args[0], "du") and !eq(args[0], "ls")) return error.Usage;
    if (args.len == 2 and !json and !(prune and (eq(args[1], "-f") or eq(args[1], "--force")))) return error.Usage;
    var out = Io.Writer.Allocating.init(init.arena.allocator());
    var count: usize = 0;
    {
        var store = Store.openCache(init, if (prune) .edit else .read) catch |err| switch (err) {
            error.FileNotFound => return files.stdout(init, "{s}\n", .{if (json) "[]" else "No build cache"}),
            else => return err,
        };
        defer store.close();
        const dir = try open(&store);
        defer dir.close(init.io);
        var it = dir.iterate();
        if (json) try out.writer.writeByte('[') else if (!prune) try out.writer.writeAll("CACHE KEY\tSTEP\tLAYER BYTES\tIMAGE\n");
        while (try it.next(init.io)) |item| {
            if (item.kind != .file or !Content.validKey(item.name)) continue;
            if (prune) {
                try dir.deleteFile(init.io, item.name);
                if (json) {
                    if (count > 0) try out.writer.writeByte(',');
                    try out.writer.print("\"{s}\"", .{item.name});
                }
            } else {
                const record = try get(init, dir, item.name) orelse continue;
                if (json) {
                    if (count > 0) try out.writer.writeByte(',');
                    try out.writer.writeAll(try std.json.Stringify.valueAlloc(store.arena, record, .{}));
                } else try out.writer.print("{s}\t{s}\t{d}\t{s}\n", .{ record.key, record.instruction, record.layer_bytes, record.digest });
            }
            count += 1;
        }
    }
    if (json) try out.writer.writeAll("]\n") else if (prune) try out.writer.print("Removed {d} build records\n", .{count});
    try Io.File.stdout().writeStreamingAll(init.io, out.written());
    if (prune and !json) return @import("catalog.zig").run(init, .{ .gc = false });
    if (prune) try @import("catalog.zig").execute(init, .{ .gc = false }, &out.writer);
    return 0;
}
