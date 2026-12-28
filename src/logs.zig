//! A detached container has one pipe reader and a fixed set of reusable
//! files. Absolute byte positions identify data across file rotations.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const mem = std.mem;
const Bytes = []const u8;
const Log = @This();
const Index = @import("logindex.zig");
const time = @import("time.zig");
pub const View = @import("logview.zig");

pub const Config = struct {
    size: u64 = 10 * 1024 * 1024,
    files: u8 = 3,

    pub fn validate(self: Config) !void {
        if (self.size == 0 or self.size > std.math.maxInt(i64)) return error.InvalidLogSize;
        if (self.files == 0 or self.files > 32) return error.InvalidLogFiles;
    }

    pub fn parseSize(value: Bytes) !u64 {
        var n: usize = 0;
        while (n < value.len and std.ascii.isDigit(value[n])) n += 1;
        const number = std.fmt.parseInt(u64, value[0..n], 10) catch return error.InvalidLogSize;
        const suffix = value[n..];
        if (suffix.len == 0 or std.ascii.eqlIgnoreCase(suffix, "b")) return number;
        inline for (.{ "k", "m", "g" }, 1..) |unit, power| {
            if (std.ascii.eqlIgnoreCase(suffix, unit) or std.ascii.eqlIgnoreCase(suffix, unit ++ "b") or
                std.ascii.eqlIgnoreCase(suffix, unit ++ "ib"))
                return std.math.mul(u64, number, 1 << (10 * power)) catch return error.InvalidLogSize;
        }
        return error.InvalidLogSize;
    }
};

files: []Io.File,
size: u64,
// The cursor stores the total bytes written and holds the writer lifetime
// lock. Older containers have only a directly appended output.log.
cursor: ?Io.File,
index: ?Index,

fn openFile(io: Io, dir: Io.Dir, name: Bytes, create: bool, writable: bool) !Io.File {
    if (create) return dir.createFile(io, name, .{ .exclusive = true, .read = true, .permissions = .fromMode(0o600) });
    // A replaced FIFO must not block the container directory lock.
    const fd = std.posix.openat(dir.handle, name, .{
        .ACCMODE = if (writable) .RDWR else .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return error.LogsUnavailable,
        error.SymLinkLoop => return error.InvalidLog,
        else => return err,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidLog;
    return file;
}

pub fn open(init: std.process.Init, dir: Io.Dir, config: ?Config, mode: enum { create, read, reopen }) !Log {
    const create = mode == .create;
    const io = init.io;
    const policy = config orelse Config{ .size = std.math.maxInt(i64), .files = 1 };
    try policy.validate();
    const files = try init.arena.allocator().alloc(Io.File, policy.files);
    var count: usize = 0;
    errdefer Io.File.closeMany(io, files[0..count]);
    for (files, 0..) |*file, i| {
        var buf: [32]u8 = undefined;
        const name = if (i == 0) "output.log" else try mem.print(&buf, "output.log.{d}", .{i});
        file.* = try openFile(io, dir, name, create, mode == .reopen);
        count += 1;
    }
    const cursor = if (config != null) try openFile(io, dir, "log.pos", create, mode == .reopen) else null;
    errdefer if (cursor) |file| file.close(io);
    if (mode != .read) try cursor.?.lock(io, .exclusive);
    if (create) {
        try cursor.?.writePositionalAll(io, &@as([8]u8, @splat(0)), 0);
    }
    const meta = if (cursor != null) openFile(io, dir, "log.meta", create, mode == .reopen) catch |err| switch (err) {
        error.LogsUnavailable => if (mode == .reopen) try openFile(io, dir, "log.meta", true, true) else null,
        else => return err,
    } else null;
    errdefer if (meta) |file| file.close(io);
    const index = if (meta) |file| Index.init(file, policy.size *| policy.files) else null;
    if (mode != .read and try meta.?.length(io) == 0) try meta.?.writePositionalAll(io, &@as([8]u8, @splat(0)), 0);
    return .{ .files = files, .size = policy.size, .cursor = cursor, .index = index };
}

pub fn close(self: Log, io: Io) void {
    Io.File.closeMany(io, self.files);
    if (self.cursor) |file| file.close(io);
    if (self.index) |index| index.file.close(io);
}

// Rotate only when another byte arrives after a full file.
fn oldest(self: Log, end: u64) u64 {
    if (end == 0) return 0;
    const used = (end - 1) / self.size + 1;
    return (used -| self.files.len) * self.size;
}

fn slot(self: Log, position: u64) Io.File {
    return self.files[(position / self.size) % self.files.len];
}

pub fn append(self: Log, io: Io, start: u64, bytes: Bytes, stream_id: Index.Stream) !u64 {
    const end = try std.math.add(u64, start, bytes.len);
    // Slot zero locks a short transfer, never a pipe read or terminal write.
    try self.files[0].lock(io, .exclusive);
    defer self.files[0].unlock(io);
    // Invalidate the cursor under the lock if a partial write fails.
    errdefer self.cursor.?.setLength(io, 0) catch {};
    // An oversized pipe read may displace entire files in one pass.
    var pos = @max(start, self.oldest(end));
    while (pos < end) {
        const file = self.slot(pos);
        const offset = pos % self.size;
        if (offset == 0) try file.setLength(io, 0);
        const n = @min(end - pos, self.size - offset);
        try file.writePositionalAll(io, bytes[pos - start ..][0..n], offset);
        pos += n;
    }
    try self.index.?.append(io, start, end, stream_id);
    var buf: [8]u8 = undefined;
    mem.writeInt(u64, &buf, end, .little);
    try self.cursor.?.writePositionalAll(io, &buf, 0);
    return end;
}

pub fn length(self: Log, io: Io) !u64 {
    const cursor = self.cursor orelse return self.files[0].length(io);
    var buf: [8]u8 = undefined;
    if (try cursor.readPositionalAll(io, &buf, 0) != buf.len) return error.LogWriteFailed;
    return mem.readInt(u64, &buf, .little);
}

const Batch = struct { n: usize, skipped: u64, more: bool, record: Index.Record };

fn copy(self: Log, io: Io, buf: []u8, start: u64) !void {
    var n: usize = 0;
    while (n < buf.len) {
        const pos = start + n;
        const local = pos % self.size;
        const take = @min(buf.len - n, self.size - local);
        if (try self.slot(pos).readPositionalAll(io, buf[n..][0..take], local) != take) return error.InvalidLog;
        n += take;
    }
}

// Search backward in bounded chunks. Release the writer between chunks.
fn tail(self: Log, io: Io, buf: []u8, view: View) !u64 {
    var pos = try self.length(io);
    var left = view.tail.?;
    if (left == 0) return pos;
    var last = true;
    var hint: ?u64 = null;
    while (pos != 0) {
        if (self.cursor != null) try self.files[0].lock(io, .shared);
        defer if (self.cursor != null) self.files[0].unlock(io);
        const end = try self.length(io);
        const floor = self.oldest(end);
        if (pos <= floor) return floor;
        var start = @max(floor, pos -| buf.len);
        if (view.structured() and self.index != null) {
            const rec = try self.index.?.find(io, pos - 1, end, &hint);
            if (hint) |seq| hint = seq -| 2;
            start = @max(start, rec.start);
            if (!view.include(rec)) {
                pos = start;
                continue;
            }
        }
        var i: usize = @intCast(pos - start);
        try self.copy(io, buf[0..i], start);
        while (i != 0) {
            i -= 1;
            if (buf[i] == '\n' and !last) {
                left -= 1;
                if (left == 0) return start + i + 1;
            }
            last = false;
        }
        pos = start;
    }
    return 0;
}

fn read(self: Log, io: Io, buf: []u8, offset: *?u64, limit: *?u64, done: bool, structured: bool, hint: *?u64) !Batch {
    if (self.cursor != null) try self.files[0].lock(io, .shared);
    defer if (self.cursor != null) self.files[0].unlock(io);
    const total = try self.length(io);
    if (done and limit.* == null) limit.* = total;
    const end = limit.* orelse total;
    const oldest_pos = @min(self.oldest(total), end);
    const start = offset.* orelse oldest_pos;
    const pos = @max(start, oldest_pos);
    if (pos > end) return error.InvalidLog;
    const record = if (structured and self.index != null and pos < end)
        try self.index.?.find(io, pos, end, hint)
    else
        Index.Record{ .start = pos, .end = end, .timestamp = null, .stream = .combined };
    const n: usize = @intCast(@min(buf.len, @min(record.end, end) - pos));
    try self.copy(io, buf[0..n], pos);
    offset.* = pos + n;
    return .{ .n = n, .skipped = pos - start, .more = pos + n < end, .record = record };
}

// Watch the pinned inode before taking the first snapshot. If the user
// has exhausted the inotify quota, poll the cursor instead.
fn watch(file: Io.File) linux.fd_t {
    const result = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    if (linux.errno(result) != .SUCCESS) return -1;
    const fd: linux.fd_t = @intCast(result);
    var path: [32]u8 = undefined;
    const link = std.mem.printSentinel(&path, "/proc/self/fd/{d}", .{file.handle}, 0) catch unreachable;
    if (linux.errno(linux.inotify_add_watch(fd, link, linux.IN.MODIFY | linux.IN.CLOSE_WRITE)) == .SUCCESS) return fd;
    _ = linux.close(fd);
    return -1;
}

pub fn stream(self: Log, io: Io, view: View) !void {
    const file = self.cursor orelse self.files[0];
    const out = Io.File.stdout();
    const events = if (view.follow) watch(file) else -1;
    defer if (events >= 0) {
        _ = linux.close(events);
    };
    var buf: [32 * 1024]u8 = undefined;
    var offset: ?u64 = if (view.tail != null) try self.tail(io, &buf, view) else null;
    var hint: ?u64 = null;
    var warned = false;
    var limit: ?u64 = null;
    var done = !view.follow;
    while (true) {
        // Check the lifetime lock before reading the final committed bytes.
        done = done or try file.tryLock(io, .shared);
        if (view.until) |until| if (time.now(io) >= until) {
            done = true;
        };
        const batch = try self.read(io, &buf, &offset, &limit, done, view.structured(), &hint);
        if (batch.skipped != 0) std.debug.print("zctr: log rotation skipped {d} bytes\n", .{batch.skipped});
        if (!warned and view.structured() and batch.n != 0 and batch.record.timestamp == null) {
            std.debug.print("zctr: capture metadata unavailable for older records\n", .{});
            warned = true;
        }
        if (batch.n != 0) view.render(io, buf[0..batch.n], batch.record) catch |err| switch (err) {
            error.BrokenPipe => return,
            else => return err,
        };
        if (batch.more) continue;
        if (done) return;

        // Also wake on downstream disconnect. The timeout covers a final
        // close notification racing the release of the writer lock.
        var fds = [_]linux.pollfd{
            .{ .fd = out.handle, .events = 0 },
            .{ .fd = events, .events = linux.POLL.IN },
        };
        var timeout: u64 = if (events >= 0) 1000 else 50;
        if (view.until) |until| timeout = @min(timeout, 1 + (until -| time.now(io)) / std.time.ns_per_ms);
        const result = linux.poll(&fds, fds.len, @intCast(timeout));
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.LogWaitFailed,
        }
        if (fds[0].revents != 0) return;
        // Notifications only signal a change. The offset determines exactly
        // which bytes to read even when the kernel coalesces events.
        if (fds[1].revents != 0) _ = linux.read(events, &buf, buf.len);
    }
}
