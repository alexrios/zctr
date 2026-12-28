//! Each capture carries absolute byte bounds, wall time and stream. Reuse
//! slots even if readers stall. The caller holds the byte ring's lock.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const time = @import("time.zig");
const Index = @This();

file: Io.File,
capacity: u64,

pub const Stream = enum(u8) { stdout, stderr, tty, combined };
pub const Record = struct {
    start: u64,
    end: u64,
    timestamp: ?u64,
    stream: Stream,
};

pub fn init(file: Io.File, budget: u64) Index {
    return .{ .file = file, .capacity = @min(budget, 65536) };
}

fn count(self: Index, io: Io) !u64 {
    var buf: [8]u8 = undefined;
    if (try self.file.readPositionalAll(io, &buf, 0) != buf.len) return error.InvalidLogIndex;
    return mem.readInt(u64, &buf, .little);
}

fn offset(self: Index, seq: u64) u64 {
    return 8 + (seq % self.capacity) * 32;
}

pub fn append(self: Index, io: Io, start: u64, end: u64, stream: Stream) !void {
    const seq = try self.count(io);
    var buf: [32]u8 = @splat(0);
    mem.writeInt(u64, buf[0..8], start, .little);
    mem.writeInt(u64, buf[8..16], end, .little);
    mem.writeInt(u64, buf[16..24], time.now(io), .little);
    buf[24] = @backingInt(stream);
    try self.file.writePositionalAll(io, &buf, self.offset(seq));
    mem.writeInt(u64, buf[0..8], try std.math.add(u64, seq, 1), .little);
    try self.file.writePositionalAll(io, buf[0..8], 0);
}

fn at(self: Index, io: Io, seq: u64) !Record {
    var buf: [32]u8 = undefined;
    if (try self.file.readPositionalAll(io, &buf, self.offset(seq)) != buf.len) return error.InvalidLogIndex;
    const start = mem.readInt(u64, buf[0..8], .little);
    const end = mem.readInt(u64, buf[8..16], .little);
    if (end <= start or buf[24] > @backingInt(Stream.tty)) return error.InvalidLogIndex;
    return .{ .start = start, .end = end, .timestamp = mem.readInt(u64, buf[16..24], .little), .stream = @fromBackingInt(buf[24]) };
}

pub fn find(self: Index, io: Io, pos: u64, end: u64, hint: *?u64) !Record {
    const n = try self.count(io);
    var lo = n -| self.capacity;
    var hi = n;
    while (lo < hi) {
        const mid = if (hint.*) |h| std.math.clamp(h, lo, hi - 1) else lo + (hi - lo) / 2;
        hint.* = null;
        const rec = try self.at(io, mid);
        if (rec.start > pos) {
            hi = mid;
        } else if (rec.end <= pos) {
            lo = mid + 1;
        } else {
            hint.* = mid + 1;
            return rec;
        }
    }
    // Older logs, or bytes that outlived the record budget, are still raw.
    const until = if (lo < n) (try self.at(io, lo)).start else end;
    if (until <= pos) return error.InvalidLogIndex;
    return .{ .start = pos, .end = until, .timestamp = null, .stream = .combined };
}
