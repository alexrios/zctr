//! Offline image references and collection of unreachable cache objects.
const std = @import("std");
const image = @import("image.zig");
const Runtime = @import("containers.zig");
const layer_cache = @import("unpacked.zig");
const Store = image.Store;
const Reference = @import("registry.zig").Reference;
const Content = @import("content.zig");
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;

const Listing = @import("listing.zig");

pub const Rmi = struct { names: []const Bytes, force: bool = false };
pub const Action = union(enum) { images: Listing, rmi: Rmi, gc: bool };

pub fn run(init: std.process.Init, action: Action) !u8 {
    var output = Io.Writer.Allocating.init(init.arena.allocator());
    try execute(init, action, &output.writer);
    // A slow consumer of a listing must not block removal or collection.
    try Io.File.stdout().writeStreamingAll(init.io, output.written());
    return 0;
}

pub fn execute(init: std.process.Init, action: Action, out: *Io.Writer) !void {
    var cache = Store.openCache(init, if (action == .images) .read else .edit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (cache) |*store| store.close();
    switch (action) {
        .images => |view| {
            if (view.format == .table) try out.writeAll("REFERENCE\tDIGEST\tLAYERS\tSTORED BYTES\n");
            if (cache) |*store| try list(store, out, view) else if (view.format == .json) try out.writeAll("[]\n");
        },
        .rmi => |req| {
            const store = if (cache) |*s| s else return error.ImageNotCached;
            for (req.names) |name| {
                if (req.force and mem.startsWith(u8, name, "sha256:")) {
                    try removeDigestAll(store, name, out);
                } else {
                    try remove(store, name);
                    try out.print("Removed reference {s}\n", .{name});
                }
            }
        },
        .gc => |dry_run| {
            const result = if (cache) |*store| try collect(store, dry_run, out) else Summary{};
            try out.print("{s} {d} bytes (blobs={d}, layers={d}, partials={d}, active={d}, metadata={d})\n", .{
                if (dry_run) "Would reclaim" else "Reclaimed", result.bytes, result.blobs, result.layers, result.partials, result.active, result.metadata,
            });
        },
    }
}

// Open each component separately. Cleanup must never follow a cache directory
// symlink, including at the intermediate "blobs" or "layers" component.
fn subdir(io: Io, parent: Dir, path: Bytes) Dir.OpenError!?Dir {
    if (mem.cutScalar(u8, path, '/')) |pair| {
        const dir = try subdir(io, parent, pair[0]) orelse return null;
        defer dir.close(io);
        return subdir(io, dir, pair[1]);
    }
    return parent.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

const Record = struct {
    key: Bytes,
    name: Bytes,
    digest: Bytes,
};

// Zig's atomic replace creates a sibling named with a random hex u64.
fn temporary(name: Bytes) bool {
    if (name.len != 16) return false;
    for (name) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}

fn records(store: *Store, mode: enum { list, exclusive }) ![]Record {
    const io = store.io;
    const arena = store.arena;
    const refs = try subdir(io, store.dir, "refs") orelse {
        // Only a completely empty cache can safely have no reference directory.
        const root = try store.dir.openDir(io, ".", .{ .iterate = true });
        defer root.close(io);
        var it = root.iterate();
        if (try it.next(io) != null) return error.MissingReferences;
        return &.{};
    };
    defer refs.close(io);
    const names = try subdir(io, store.dir, "names");
    defer if (names) |dir| dir.close(io);
    var result: std.ArrayList(Record) = .empty;
    var it = refs.iterate();
    while (try it.next(io)) |file| {
        // Listings can overlap an atomic publication. With the exclusive
        // guard held, an unexpected reference filename requires inspection.
        if (mode == .list and file.kind == .file and temporary(file.name)) continue;
        if (!Content.validKey(file.name) or file.kind != .file) return error.InvalidReference;
        const key = try arena.dupe(u8, file.name);
        const digest = try refs.readFileAlloc(io, key, arena, .limited(72));
        try Content.validate(digest);
        const label = if (names) |dir| dir.readFileAlloc(io, key, arena, .limited(1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        } else null;
        if (label) |name| {
            const ref = try Reference.parse(arena, name);
            const hash = Content.hash(name);
            if (!mem.eql(u8, key, hash[7..]) or !mem.eql(u8, name, try ref.canonical(arena))) return error.InvalidReference;
            if (mem.startsWith(u8, ref.selector, "sha256:") and !mem.eql(u8, ref.selector, digest)) return error.InvalidReference;
        }
        try result.append(arena, .{ .key = key, .name = label orelse try arena.print("ref@{s}", .{key}), .digest = digest });
    }
    return result.items;
}

// Only retain one parsed index, manifest and config at a time. Callers copy
// the small fields needed after the next inspection.
fn inspect(store: *Store, scratch: *std.heap.ArenaAllocator, digest: Bytes) !image.Image {
    _ = scratch.reset(.retain_capacity);
    var reader = store.*;
    reader.arena = scratch.allocator();
    reader.target = null;
    return reader.inspect(digest);
}

const IndexSummary = struct { layers: usize, bytes: usize };

fn indexSummaryAt(reader: *Store, digest: Bytes, depth: u8) anyerror!IndexSummary {
    if (depth >= image.max_index_depth) return error.TooManyIndexLevels;
    const doc = try reader.document(try reader.metadata(.manifests, digest, null));
    const entries = doc.manifests orelse return error.NoMatchingPlatform;
    var layers_count: usize = 0;
    var bytes_count: usize = 0;
    for (entries) |entry| {
        if (!image.Document.validManifest(entry.mediaType) and !image.Document.validIndex(entry.mediaType)) continue;
        reader.dir.access(reader.io, try reader.blobPath(entry.digest), .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (image.Document.validIndex(entry.mediaType)) {
            const sub = try indexSummaryAt(reader, entry.digest, depth + 1);
            layers_count += sub.layers;
            bytes_count += sub.bytes;
            continue;
        }
        const img = try reader.inspect(entry.digest);
        layers_count += img.layers.len;
        for (img.layers) |l| bytes_count += l.size;
    }
    return .{ .layers = layers_count, .bytes = bytes_count };
}

fn indexSummary(store: *Store, scratch: *std.heap.ArenaAllocator, digest: Bytes) !IndexSummary {
    _ = scratch.reset(.retain_capacity);
    var reader = store.*;
    reader.arena = scratch.allocator();
    reader.target = null;
    return indexSummaryAt(&reader, digest, 0);
}

fn retainGraphAt(reader: *Store, digest: Bytes, blobs: *std.BufSet, layers: *std.BufSet, depth: u8) anyerror!void {
    if (depth >= image.max_index_depth) return error.TooManyIndexLevels;
    const doc = try reader.document(try reader.metadata(.manifests, digest, null));
    try blobs.insert(digest[7..]);
    if (doc.manifests) |entries| {
        var found_member = false;
        for (entries) |entry| {
            reader.dir.access(reader.io, try reader.blobPath(entry.digest), .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (!image.Document.validManifest(entry.mediaType) and !image.Document.validIndex(entry.mediaType)) {
                try blobs.insert(entry.digest[7..]);
                continue;
            }
            found_member = true;
            if (image.Document.validIndex(entry.mediaType)) {
                try retainGraphAt(reader, entry.digest, blobs, layers, depth + 1);
                continue;
            }
            const img = try reader.inspect(entry.digest);
            try blobs.insert(img.manifest_digest[7..]);
            try blobs.insert(img.config_digest[7..]);
            for (img.layers, img.diff_ids) |desc, diff_id| {
                try blobs.insert(desc.digest[7..]);
                try layers.insert(diff_id[7..]);
            }
        }
        // Empty indexes from `manifest create` have zero entries; non-empty
        // upstream indexes must have at least one cached platform manifest.
        if (entries.len != 0 and !found_member) return error.MissingManifestMember;
        return;
    }
    const img = try reader.inspect(digest);
    try blobs.insert(img.manifest_digest[7..]);
    try blobs.insert(img.config_digest[7..]);
    for (img.layers, img.diff_ids) |desc, diff_id| {
        try blobs.insert(desc.digest[7..]);
        try layers.insert(diff_id[7..]);
    }
}

fn retainGraph(store: *Store, scratch: *std.heap.ArenaAllocator, digest: Bytes, blobs: *std.BufSet, layers: *std.BufSet) !void {
    _ = scratch.reset(.retain_capacity);
    var reader = store.*;
    reader.arena = scratch.allocator();
    reader.target = null;
    return retainGraphAt(&reader, digest, blobs, layers, 0);
}

const ImageRow = struct {
    reference: Bytes,
    digest: Bytes,
    layers: ?usize = null,
    stored_bytes: ?usize = null,
    failure: ?Bytes = null,

    fn less(view: Listing, a: ImageRow, b: ImageRow) bool {
        const names = mem.order(u8, a.reference, b.reference);
        const order = switch (view.sort) {
            .digest => mem.order(u8, a.digest, b.digest),
            .layers => std.math.order(a.layers orelse 0, b.layers orelse 0),
            .size => std.math.order(a.stored_bytes orelse 0, b.stored_bytes orelse 0),
            else => names,
        };
        return view.before(order, names);
    }
};

fn list(store: *Store, out: *Io.Writer, view: Listing) !void {
    const refs = try records(store, .list);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var sizes = std.StringHashMap(ImageRow).init(store.arena);
    var rows: std.ArrayList(ImageRow) = .empty;
    for (refs) |ref| {
        if (!view.matches(.name, ref.name) or !view.matches(.digest, ref.digest)) continue;
        const entry = try sizes.getOrPut(ref.digest);
        if (!entry.found_existing) {
            const row = entry.value_ptr;
            row.* = .{ .reference = ref.name, .digest = ref.digest };
            if (inspect(store, &scratch, ref.digest)) |img| {
                var size: usize = 0;
                for (img.layers) |layer| size += layer.size;
                row.layers = img.layers.len;
                row.stored_bytes = size;
            } else |err| switch (err) {
                error.NoMatchingPlatform => {
                    if (indexSummary(store, &scratch, ref.digest)) |summary| {
                        row.layers = summary.layers;
                        row.stored_bytes = summary.bytes;
                    } else |inner| row.failure = @errorName(inner);
                },
                else => row.failure = @errorName(err),
            }
        }
        var row = entry.value_ptr.*;
        row.reference = ref.name;
        try rows.append(store.arena, row);
    }
    mem.sortUnstable(ImageRow, rows.items, view, ImageRow.less);
    if (view.format == .json) return out.print("{s}\n", .{try std.json.Stringify.valueAlloc(store.arena, rows.items, .{})});
    for (rows.items) |row| {
        if (view.format == .quiet) {
            try out.print("{s}\n", .{row.digest});
            continue;
        }
        try out.print("{s}\t{s}\t", .{ row.reference, row.digest });
        if (row.failure) |err| try out.print("-\t{s}\n", .{err}) else try out.print("{d}\t{d}\n", .{ row.layers.?, row.stored_bytes.? });
    }
}

fn removalKey(store: *Store, input: Bytes) !Bytes {
    if (mem.cutPrefix(u8, input, "ref@")) |key| {
        if (Content.validKey(key)) return key;
    }
    if (mem.startsWith(u8, input, "sha256:")) {
        try Content.validate(input);
        var found: ?Bytes = null;
        for (try records(store, .exclusive)) |ref| {
            if (!mem.eql(u8, input, ref.digest)) continue;
            if (found != null) return error.AmbiguousImageDigest;
            found = ref.key;
        }
        return found orelse error.ImageNotCached;
    }
    const ref = try Reference.parse(store.arena, input);
    const hash = Content.hash(try ref.canonical(store.arena));
    return store.arena.dupe(u8, hash[7..]);
}

fn removeDigestAll(store: *Store, digest: Bytes, out: *Io.Writer) !void {
    const io = store.io;
    try Content.validate(digest);
    const refs = try subdir(io, store.dir, "refs") orelse return error.ImageNotCached;
    defer refs.close(io);
    const names = try subdir(io, store.dir, "names");
    defer if (names) |dir| dir.close(io);
    var matched: usize = 0;
    for (try records(store, .exclusive)) |rec| {
        if (!mem.eql(u8, digest, rec.digest)) continue;
        refs.deleteFile(io, rec.key) catch |err| {
            if (err != error.FileNotFound) return err;
            continue;
        };
        if (names) |dir| dir.deleteFile(io, rec.key) catch |err| {
            if (err != error.FileNotFound) return err;
        };
        matched += 1;
        try out.print("Removed reference {s}\n", .{rec.name});
    }
    if (matched == 0) return error.ImageNotCached;
}

fn remove(store: *Store, input: Bytes) !void {
    const io = store.io;
    const key = try removalKey(store, input);
    const refs = try subdir(io, store.dir, "refs") orelse return error.ImageNotCached;
    defer refs.close(io);
    const names = try subdir(io, store.dir, "names");
    defer if (names) |dir| dir.close(io);
    refs.deleteFile(io, key) catch |err| switch (err) {
        error.FileNotFound => return error.ImageNotCached,
        else => return err,
    };
    if (names) |dir| dir.deleteFile(io, key) catch |err| {
        if (err != error.FileNotFound) return err;
    };
}

const Set = std.StringHashMap(void);
const Summary = struct {
    bytes: u64 = 0,
    blobs: usize = 0,
    layers: usize = 0,
    partials: usize = 0,
    active: usize = 0,
    metadata: usize = 0,
};

const Plan = struct {
    const Kind = enum { blob, layer, partial, transfer, metadata };
    const Item = struct { dir: Dir, name: Bytes, kind: Kind };

    items: std.ArrayList(Item) = .empty,
    summary: Summary = .{},

    fn add(self: *Plan, store: *Store, dir: Dir, name: Bytes, kind: Kind) !void {
        const io = store.io;
        switch (kind) {
            .blob => self.summary.blobs += 1,
            .layer => self.summary.layers += 1,
            .partial, .transfer => self.summary.partials += 1,
            .metadata => self.summary.metadata += 1,
        }
        if (kind == .layer or kind == .partial) {
            const tree = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            defer tree.close(io);
            var walk = try tree.walk(store.arena);
            defer walk.deinit();
            while (try walk.next(io)) |entry| {
                if (entry.kind == .directory) continue;
                const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
                self.summary.bytes += stat.size;
            }
        } else {
            self.summary.bytes += (try dir.statFile(io, name, .{ .follow_symlinks = false })).size;
        }
        try self.items.append(store.arena, .{ .dir = dir, .name = try store.arena.dupe(u8, name), .kind = kind });
    }

    fn apply(self: *const Plan, store: *Store) !void {
        // Move each published tree out of lookup before recursive deletion.
        // An interrupted sweep leaves only a recoverable staging directory.
        for (self.items.items) |item| {
            if (item.kind == .partial) try item.dir.deleteTree(store.io, item.name);
        }
        for (self.items.items) |item| switch (item.kind) {
            .partial => {},
            .layer => {
                const stage = try store.arena.print(".{s}.partial", .{item.name});
                try item.dir.renamePreserve(item.name, item.dir, stage, store.io);
                try item.dir.deleteTree(store.io, stage);
            },
            .metadata, .blob, .transfer => try item.dir.deleteFile(store.io, item.name),
        };
    }
};

fn collect(store: *Store, dry_run: bool, out: *Io.Writer) !Summary {
    const io = store.io;
    const arena = store.arena;
    var plan: Plan = .{};
    var roots = Set.init(arena);
    try @import("buildcache.zig").retain(store, &roots);
    var refs = Set.init(arena);
    for (try records(store, .exclusive)) |ref| {
        try roots.put(ref.digest, {});
        try refs.put(ref.key, {});
    }

    // New leases cannot appear while the cache is locked exclusively. A
    // running image can exit during collection, in which case it survives
    // until the next pass.
    const leases = try subdir(io, store.dir, "leases");
    defer if (leases) |dir| dir.close(io);
    var active = Set.init(arena);
    if (leases) |dir| {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) return error.InvalidLease;
            if (temporary(entry.name)) {
                try plan.add(store, dir, entry.name, .metadata);
                continue;
            }
            // Older versions used a single empty lock file per image.
            const legacy = Content.validKey(entry.name);
            if (!legacy and !Runtime.validId(entry.name)) return error.InvalidLease;
            const file = try dir.openFile(io, entry.name, .{ .follow_symlinks = false });
            defer file.close(io);
            var live = !try file.tryLock(io, .exclusive);
            const digest = if (legacy) try arena.print("sha256:{s}", .{entry.name}) else blk: {
                var buf: [2 * Dir.max_path_bytes + 73]u8 = undefined;
                const lease = try layer_cache.readLease(io, file, entry.name, &buf);
                if (!live) live = try Runtime.hasWorkload(io, arena, lease.bundle);
                if (!live) if (lease.definition) |path| {
                    const record = try std.fs.path.join(arena, &.{ path, "definition.json" });
                    if (Dir.accessAbsolute(io, record, .{})) |_| {
                        try roots.put(try arena.dupe(u8, lease.digest), {});
                        continue;
                    } else |err| if (err != error.FileNotFound) return err;
                };
                break :blk try arena.dupe(u8, lease.digest);
            };
            if (live) {
                try roots.put(digest, {});
                try active.put(digest, {});
            } else if (!legacy or !roots.contains(digest)) try plan.add(store, dir, entry.name, .metadata);
        }
    }
    plan.summary.active = active.count();

    // Finish validating every live graph before deleting anything. Blob
    // digests and DiffIDs are independent, even for differently encoded tars.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var blobs = std.BufSet.init(arena);
    var layers = std.BufSet.init(arena);
    var keys = roots.keyIterator();
    while (keys.next()) |digest| {
        try retainGraph(store, &scratch, digest.*, &blobs, &layers);
    }

    const names = try subdir(io, store.dir, "names");
    defer if (names) |dir| dir.close(io);
    if (names) |dir| {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .file and Content.validKey(entry.name) and !refs.contains(entry.name))
                try plan.add(store, dir, entry.name, .metadata);
        }
    }
    const objects = try subdir(io, store.dir, "blobs/sha256");
    defer if (objects) |dir| dir.close(io);
    if (objects) |dir| {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const part = mem.cutSuffix(u8, entry.name, ".part");
            if (temporary(entry.name) or (part != null and Content.validKey(part.?))) {
                try plan.add(store, dir, entry.name, .transfer);
            } else if (Content.validKey(entry.name) and !blobs.contains(entry.name)) try plan.add(store, dir, entry.name, .blob);
        }
    }
    const verified = try subdir(io, store.dir, "verified");
    defer if (verified) |dir| dir.close(io);
    if (verified) |dir| {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (temporary(entry.name) or (Content.validKey(entry.name) and !blobs.contains(entry.name))) {
                try plan.add(store, dir, entry.name, .metadata);
            }
        }
    }
    const unpacked = try subdir(io, store.dir, "layers/v1");
    defer if (unpacked) |dir| dir.close(io);
    if (unpacked) |dir| {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const name = entry.name;
            if (entry.kind == .directory and Content.validKey(name) and !layers.contains(name)) {
                try plan.add(store, dir, name, .layer);
            } else if (mem.cutPrefix(u8, name, ".")) |rest| {
                if (mem.cutSuffix(u8, rest, ".partial")) |key| {
                    if (entry.kind == .directory and Content.validKey(key)) try plan.add(store, dir, name, .partial);
                } else if (mem.cutSuffix(u8, rest, ".lock")) |key| {
                    if (entry.kind == .file and Content.validKey(key) and !layers.contains(key)) try plan.add(store, dir, name, .metadata);
                }
            }
        }
    }
    if (dry_run) {
        for (plan.items.items) |item| {
            if (item.kind != .metadata) try out.print("{t}\t{s}\n", .{ item.kind, item.name });
        }
    } else try plan.apply(store);
    return plan.summary;
}
