//! Two bounded generations of private lifecycle records. No command line,
//! environment, probe output, or credentials are written to the event log.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const Options = @import("options.zig");
const files = @import("files.zig");
const time = @import("time.zig");
const eq = Options.eq;
const max_bytes = 1024 * 1024;
const current = "events.jsonl";
const previous = "events.1.jsonl";

const Record = struct {
    time_ns: u64,
    action: Bytes,
    id: Bytes,
    name: ?Bytes,
    exit_code: ?u8,
};

pub fn record(init: std.process.Init, id: Bytes, name: ?Bytes, action: Bytes, code: ?u8) void {
    append(init, .{ .time_ns = time.now(init.io), .action = action, .id = id, .name = name, .exit_code = code }) catch |err| {
        std.debug.print("zctr: event history unavailable ({s})\n", .{@errorName(err)});
    };
}

fn append(init: std.process.Init, event: Record) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const dir = try files.private(io, .cwd(), try files.base(init, .data));
    defer dir.close(io);
    const lock = try dir.openFile(io, ".", .{ .lock = .exclusive });
    defer lock.close(io);
    const bytes = try std.json.Stringify.valueAlloc(arena, event, .{});
    const line = try arena.print("{s}\n", .{bytes});
    const options: Dir.CreateFileOptions = .{ .truncate = false, .permissions = .fromMode(0o600) };
    const file = try dir.createFile(io, current, options);
    defer file.close(io);
    const offset = try file.length(io);
    if (offset +| line.len > max_bytes) {
        try dir.rename(current, dir, previous, io);
        try files.atomic(io, dir, current, line);
    } else try file.writePositionalAll(io, line, offset);
}

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var json = false;
    var target: ?Bytes = null;
    var since: u64 = 0;
    var until: u64 = std.math.maxInt(u64);
    const now = time.now(io);
    var pos: usize = 0;
    while (pos < args.len) : (pos += 1) {
        if (eq(args[pos], "--json")) {
            json = true;
        } else if (try Options.value(args, &pos, "--since")) |raw| {
            since = try time.parse(raw, now);
        } else if (try Options.value(args, &pos, "--until")) |raw| {
            until = try time.parse(raw, now);
        } else if (try Options.value(args, &pos, "--container")) |raw| {
            if (raw.len == 0) return error.Usage;
            target = raw;
        } else return error.Usage;
    }
    const dir = try files.private(io, .cwd(), try files.base(init, .data));
    defer dir.close(io);
    var history: [2]Bytes = undefined;
    {
        const lock = try dir.openFile(io, ".", .{ .lock = .shared });
        defer lock.close(io);
        for (&history, [_]Bytes{ previous, current }) |*slot, path| {
            slot.* = dir.readFileAlloc(io, path, arena, .limited(max_bytes)) catch |err| switch (err) {
                error.FileNotFound => "",
                else => return err,
            };
        }
    }
    var buffer: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buffer);
    for (history) |chunk| {
        var lines = std.mem.tokenizeScalar(u8, chunk, '\n');
        while (lines.next()) |line| {
            const event = std.json.parseFromSliceLeaky(Record, arena, line, .{}) catch continue;
            if (event.time_ns < since or event.time_ns > until) continue;
            if (target) |name| if (!eq(event.name orelse "", name) and !std.mem.startsWith(u8, event.id, name)) continue;
            if (json) {
                try out.interface.print("{s}\n", .{line});
            } else {
                var buf: [30]u8 = undefined;
                try out.interface.print("{s}\t{s}\t{s}\t{s}\n", .{ time.format(&buf, event.time_ns), event.action, event.id, event.name orelse "-" });
            }
        }
    }
    try out.interface.flush();
    return 0;
}
