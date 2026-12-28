//! A detached container has one pipe reader and a fixed set of reusable
//! files. Absolute byte positions identify data across file rotations.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const mem = std.mem;
const Bytes = []const u8;
const Log = @This();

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

fn openFile(io: Io, dir: Io.Dir, name: Bytes, create: bool) !Io.File {
    if (create) return dir.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    // A replaced FIFO must not block the container directory lock.
    const fd = std.posix.openat(dir.handle, name, .{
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

pub fn open(init: std.process.Init, dir: Io.Dir, config: ?Config, mode: enum { create, read }) !Log {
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
        file.* = try openFile(io, dir, name, create);
        count += 1;
    }
    const cursor = if (config != null) try openFile(io, dir, "log.pos", create) else null;
    errdefer if (cursor) |file| file.close(io);
    if (create) {
        try cursor.?.lock(io, .exclusive);
        try cursor.?.writePositionalAll(io, &@as([8]u8, @splat(0)), 0);
    }
    return .{ .files = files, .size = policy.size, .cursor = cursor };
}

pub fn close(self: Log, io: Io) void {
    Io.File.closeMany(io, self.files);
    if (self.cursor) |file| file.close(io);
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

fn append(self: Log, io: Io, start: u64, bytes: Bytes) !u64 {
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
    var buf: [8]u8 = undefined;
    mem.writeInt(u64, &buf, end, .little);
    try self.cursor.?.writePositionalAll(io, &buf, 0);
    return end;
}

// The launcher waits for readiness before handing the write end to crun.
// Only EOF from this container's pipe controls the helper's lifetime.
pub fn capture(init: std.process.Init, config: Config) !u8 {
    const io = init.io;
    if (linux.errno(linux.setsid()) != .SUCCESS) return error.SessionSetupFailed;
    _ = std.posix.prctl(.SET_NAME, .{@intFromPtr("zctr-log")}) catch {};
    const log = try open(init, .cwd(), config, .create);
    defer log.close(io);
    // A reader woken by CLOSE_WRITE must already see the final state.
    defer log.cursor.?.unlock(io);
    try Io.File.stdout().writeStreamingAll(io, "1");
    Io.File.stdout().close(io);
    var buf: [32 * 1024]u8 = undefined;
    var pos: u64 = 0;
    var failed = false;
    while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => return if (failed) 125 else 0,
            else => return err,
        };
        if (n == 0 or failed) continue;
        pos = log.append(io, pos, buf[0..n]) catch {
            // Keep draining after a storage failure to avoid a broken pipe.
            failed = true;
            continue;
        };
    }
}

fn length(self: Log, io: Io) !u64 {
    const cursor = self.cursor orelse return self.files[0].length(io);
    var buf: [8]u8 = undefined;
    if (try cursor.readPositionalAll(io, &buf, 0) != buf.len) return error.LogWriteFailed;
    return mem.readInt(u64, &buf, .little);
}

const Batch = struct { n: usize, skipped: u64, more: bool };

fn read(self: Log, io: Io, buf: []u8, offset: *?u64, limit: *?u64, done: bool) !Batch {
    if (self.cursor != null) try self.files[0].lock(io, .shared);
    defer if (self.cursor != null) self.files[0].unlock(io);
    const total = try self.length(io);
    if (done and limit.* == null) limit.* = total;
    const end = limit.* orelse total;
    const oldest_pos = @min(self.oldest(total), end);
    const start = offset.* orelse oldest_pos;
    var pos = @max(start, oldest_pos);
    const skipped = pos - start;
    var n: usize = 0;
    while (pos < end and n < buf.len) {
        const local = pos % self.size;
        const take = @min(buf.len - n, end - pos, self.size - local);
        if (try self.slot(pos).readPositionalAll(io, buf[n..][0..take], local) != take) return error.InvalidLog;
        n += take;
        pos += take;
    }
    offset.* = pos;
    return .{ .n = n, .skipped = skipped, .more = pos < end };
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

pub fn stream(self: Log, io: Io, follow: bool) !void {
    const file = self.cursor orelse self.files[0];
    const out = Io.File.stdout();
    const events = if (follow) watch(file) else -1;
    defer if (events >= 0) {
        _ = linux.close(events);
    };
    var buf: [32 * 1024]u8 = undefined;
    var offset: ?u64 = null;
    var limit: ?u64 = null;
    var done = !follow;
    while (true) {
        // Check the lifetime lock before reading the final committed bytes.
        done = done or try file.tryLock(io, .shared);
        const batch = try self.read(io, &buf, &offset, &limit, done);
        if (batch.skipped != 0) std.debug.print("zctr: log rotation skipped {d} bytes\n", .{batch.skipped});
        out.writeStreamingAll(io, buf[0..batch.n]) catch |err| switch (err) {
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
        const result = linux.poll(&fds, fds.len, if (events >= 0) 1000 else 50);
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
