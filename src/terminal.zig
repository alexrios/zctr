//! Signal handling and terminal ownership for foreground crun clients.
const std = @import("std");
const linux = std.os.linux;
const files = @import("files.zig");
const Io = std.Io;
const Bytes = []const u8;
const Terminal = @This();

saved: ?linux.termios,
mask: linux.sigset_t,
signals: linux.fd_t,

pub fn open() !Terminal {
    var saved: linux.termios = undefined;
    const tty = linux.errno(linux.tcgetattr(0, &saved)) == .SUCCESS;
    var set = linux.sigemptyset();
    for ([_]linux.SIG{ .INT, .TERM, .HUP, .QUIT, .WINCH, .USR1, .USR2 }) |sig| linux.sigaddset(&set, sig);
    var mask: linux.sigset_t = undefined;
    if (linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &set, &mask)) != .SUCCESS) return error.SignalSetupFailed;
    errdefer _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
    const fd = linux.signalfd(-1, &set, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
    if (linux.errno(fd) != .SUCCESS) return error.SignalSetupFailed;
    return .{ .saved = if (tty) saved else null, .mask = mask, .signals = @intCast(fd) };
}

pub fn close(self: *Terminal) void {
    if (self.saved) |*saved| _ = linux.tcsetattr(0, .NOW, saved);
    _ = linux.close(self.signals);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &self.mask, null);
}

pub fn next(self: Terminal) ?linux.SIG {
    var info: linux.signalfd_siginfo = undefined;
    if (linux.read(self.signals, @ptrCast(&info), @sizeOf(@TypeOf(info))) != @sizeOf(@TypeOf(info))) return null;
    return @fromBackingInt(@intCast(info.signo));
}

pub fn wait(io: Io, child: *std.process.Child) !u8 {
    var term = try open();
    defer term.close();
    const pid = child.id.?;
    const rc = linux.pidfd_open(pid, 0);
    if (linux.errno(rc) != .SUCCESS) return error.PidfdUnavailable;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var fds = [_]linux.pollfd{ .{ .fd = fd, .events = linux.POLL.IN }, .{ .fd = term.signals, .events = linux.POLL.IN } };
    while (true) {
        switch (linux.errno(linux.poll(&fds, 2, -1))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.RuntimeWaitFailed,
        }
        if (fds[0].revents != 0) break;
        while (term.next()) |sig| _ = linux.pidfd_send_signal(fd, sig, null, 0);
    }
    return files.code(try child.wait(io));
}

pub const Size = struct { height: u16, width: u16 };

pub fn size() Size {
    var winsize: std.posix.winsize = undefined;
    if (linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&winsize)) == 0 and winsize.row != 0 and winsize.col != 0)
        return .{ .height = winsize.row, .width = winsize.col };
    return .{ .height = 24, .width = 80 };
}

pub fn isTty() bool {
    var attr: linux.termios = undefined;
    return linux.tcgetattr(0, &attr) == 0;
}

pub fn raw(self: *Terminal) !void {
    var attr = self.saved orelse return;
    attr.iflag.BRKINT = false;
    attr.iflag.ICRNL = false;
    attr.iflag.INPCK = false;
    attr.iflag.ISTRIP = false;
    attr.iflag.IXON = false;
    attr.oflag.OPOST = false;
    attr.cflag.CSIZE = .CS8;
    attr.lflag.ECHO = false;
    attr.lflag.ICANON = false;
    attr.lflag.IEXTEN = false;
    attr.lflag.ISIG = false;
    attr.cc[@backingInt(linux.V.MIN)] = 1;
    attr.cc[@backingInt(linux.V.TIME)] = 0;
    if (linux.tcsetattr(0, .NOW, &attr) != 0) return error.TerminalSetupFailed;
}

pub const Pty = struct {
    master: linux.fd_t,
    slave: Io.File,

    pub fn create() !Pty {
        const fd = try std.posix.openat(linux.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOCTTY = true }, 0);
        errdefer _ = linux.close(fd);
        const unlock: c_int = 0;
        if (linux.ioctl(fd, linux.T.IOCSPTLCK, @intFromPtr(&unlock)) != 0) return error.PtyAllocationFailed;
        const flags: linux.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NOCTTY = true };
        const slave = linux.ioctl(fd, linux.T.IOCGPTPEER, @as(u32, @bitCast(flags)));
        if (linux.errno(slave) != .SUCCESS) return error.PtyAllocationFailed;
        resize(fd, size());
        return .{ .master = fd, .slave = .{ .handle = @intCast(slave), .flags = .{ .nonblocking = false } } };
    }

    pub fn resize(fd: linux.fd_t, dimensions: Size) void {
        const ws = std.posix.winsize{ .row = dimensions.height, .col = dimensions.width, .xpixel = 0, .ypixel = 0 };
        _ = linux.ioctl(fd, linux.T.IOCSWINSZ, @intFromPtr(&ws));
    }

    pub fn close(self: *Pty) void {
        if (self.slave.handle >= 0) _ = linux.close(self.slave.handle);
        _ = linux.close(self.master);
    }

    pub fn release(self: *Pty) void {
        std.debug.assert(self.master >= 0);
        if (self.slave.handle >= 0) {
            _ = linux.close(self.slave.handle);
            self.slave.handle = -1;
        }
    }
};

pub fn relay(init: std.process.Init, child: *std.process.Child, pty: Pty, interactive: bool) !u8 {
    var sig = try open();
    defer sig.close();
    if (interactive) try sig.raw();
    var fds = [_]linux.pollfd{
        .{ .fd = pty.master, .events = linux.POLL.IN },
        .{ .fd = if (interactive) 0 else -1, .events = linux.POLL.IN },
        .{ .fd = sig.signals, .events = linux.POLL.IN },
    };
    var buf: [8192]u8 = undefined;
    while (true) {
        const rc = linux.poll(&fds, fds.len, -1);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return error.TerminalIoFailed;
        if (fds[0].revents != 0) {
            const n = linux.read(pty.master, &buf, buf.len);
            if (linux.errno(n) == .IO or n == 0) break;
            if (linux.errno(n) != .SUCCESS) return error.TerminalIoFailed;
            try Io.File.stdout().writeStreamingAll(init.io, buf[0..n]);
        }
        if (fds[1].revents != 0) {
            const n = linux.read(0, &buf, 4096);
            if (n == 0 or linux.errno(n) != .SUCCESS) {
                fds[1].fd = -1;
                _ = linux.write(pty.master, "\x04", 1);
            } else if (linux.write(pty.master, &buf, n) != n) return error.TerminalIoFailed;
        }
        while (sig.next()) |signal| {
            if (signal == .WINCH) Pty.resize(pty.master, size());
            _ = linux.kill(child.id.?, signal);
        }
    }
    return files.code(try child.wait(init.io));
}
