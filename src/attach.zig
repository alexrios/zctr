//! Replay the existing log and send framed input and window changes through
//! a private, per-bundle Unix socket. Ctrl-P Ctrl-Q detaches the client.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Terminal = @import("terminal.zig");
const Runtime = @import("containers.zig");
const files = @import("files.zig");
const Bytes = []const u8;

pub fn channel(dir: Io.Dir, server: bool) !linux.fd_t {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.AttachSocketFailed;
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);
    var addr = linux.sockaddr.un{ .path = @splat(0) };
    const path = if (server) "input" else try std.fmt.bufPrint(&addr.path, "/proc/self/fd/{d}/input", .{dir.handle});
    if (server) @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(2 + path.len + 1);
    const call = if (server) linux.bind(fd, @ptrCast(&addr), len) else linux.connect(fd, &addr, len);
    if (linux.errno(call) != .SUCCESS) return error.AttachSocketFailed;
    return fd;
}

fn send(fd: linux.fd_t, data: Bytes) !void {
    if (linux.sendto(fd, data.ptr, data.len, linux.MSG.NOSIGNAL, null, 0) != data.len) return error.AttachDisconnected;
}

fn resize(fd: linux.fd_t) !void {
    const size = Terminal.size();
    var buf: [5]u8 = undefined;
    buf[0] = 'w';
    std.mem.writeInt(u16, buf[1..3], size.height, .little);
    std.mem.writeInt(u16, buf[3..5], size.width, .little);
    try send(fd, &buf);
}

pub fn run(init: std.process.Init, target: Bytes) !u8 {
    const io = init.io;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const entry = try runtime.lookup(target);
    if (!entry.active or entry.pid == null) return error.ContainerNotRunning;
    if (entry.info.log == null) return error.LogsUnavailable;
    const def = try runtime.definition(entry.id);
    const dir = try runtime.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const fd = if (def.spec.interactive or def.spec.tty) try channel(dir, false) else -1;
    defer if (fd >= 0) {
        _ = linux.close(fd);
    };
    var reader = try std.process.spawn(io, .{ .argv = &.{ "/proc/self/exe", "logs", "-f", entry.id }, .stdin = .ignore });
    defer if (reader.id != null) reader.kill(io);
    const watch = linux.pidfd_open(reader.id.?, 0);
    if (linux.errno(watch) != .SUCCESS) return error.PidfdUnavailable;
    const pidfd: linux.fd_t = @intCast(watch);
    defer _ = linux.close(pidfd);
    var term = try Terminal.open();
    defer term.close();
    if (def.spec.tty) {
        if (def.spec.interactive) try term.raw();
        try resize(fd);
    }
    var fds = [_]linux.pollfd{
        .{ .fd = pidfd, .events = linux.POLL.IN },
        .{ .fd = if (def.spec.interactive) 0 else -1, .events = linux.POLL.IN },
        .{ .fd = term.signals, .events = linux.POLL.IN },
    };
    var pending = false;
    while (true) {
        const rc = linux.poll(&fds, fds.len, -1);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return error.TerminalIoFailed;
        if (fds[0].revents != 0) {
            const code = files.code(try reader.wait(io));
            if (code != 0) return code;
            return (runtime.readStatus(entry.id) catch return 0).exit_code orelse 0;
        }
        while (term.next()) |sig| {
            if (sig == .WINCH) {
                if (def.spec.tty) try resize(fd);
            } else return 0;
        }
        if (fds[1].revents != 0) {
            var buf: [4096]u8 = undefined;
            const n = linux.read(0, &buf, buf.len - 2);
            if (n == 0 or linux.errno(n) != .SUCCESS) {
                fds[1].fd = -1;
                continue;
            }
            var out: [4096]u8 = undefined;
            out[0] = 'i';
            var pos: usize = 1;
            for (buf[0..n]) |c| {
                if (pending) {
                    if (c == 17) {
                        if (pos > 1) try send(fd, out[0..pos]);
                        return 0;
                    }
                    out[pos] = 16;
                    pos += 1;
                }
                pending = c == 16;
                if (!pending) {
                    out[pos] = c;
                    pos += 1;
                }
            }
            if (pos > 1) try send(fd, out[0..pos]);
        }
    }
}
