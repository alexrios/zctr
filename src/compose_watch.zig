//! File-watching loop for `zctr compose watch` backed by Linux inotify.
//! Uses sigaction + atomic stop flag (never sigprocmask) so child helpers
//! and containers spawned during rebuild/restart never inherit blocked signals.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const mem = std.mem;
const Bytes = []const u8;
const Project = @import("composefile.zig");
const Runtime = @import("containers.zig");
const files = @import("files.zig");
const eq = @import("options.zig").eq;

const max_watches: usize = 4096;
var stop_flag: std.atomic.Value(bool) = .init(false);

fn handleSignal(_: linux.SIG) callconv(.c) void {
    stop_flag.store(true, .release);
}

fn installSignals() void {
    stop_flag.store(false, .release);
    const act = linux.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.INT, &act, null);
    _ = linux.sigaction(.TERM, &act, null);
}

const WatchEntry = struct {
    service: Bytes,
    rule_idx: usize,
    root_path: Bytes,
    dir_path: Bytes,
    rel_prefix: Bytes,
};

extern "c" fn fnmatch(pattern: [*:0]const u8, name: [*:0]const u8, flags: c_int) c_int;

fn ignored(rel: Bytes, patterns: []const Bytes) bool {
    var parts = mem.tokenizeScalar(u8, rel, '/');
    while (parts.next()) |p| {
        if (eq(p, ".git")) return true;
    }
    for (patterns) |raw| {
        const pat = mem.trim(u8, raw, "/");
        if (pat.len == 0) continue;
        if (eq(rel, pat) or mem.startsWith(u8, rel, pat) and rel.len > pat.len and rel[pat.len] == '/') return true;
        const p_z = std.posix.toPosixPath(pat) catch continue;
        const r_z = std.posix.toPosixPath(rel) catch continue;
        if (fnmatch(&p_z, &r_z, 0) == 0) return true;
        const base = std.fs.path.basename(rel);
        const b_z = std.posix.toPosixPath(base) catch continue;
        if (fnmatch(&p_z, &b_z, 0) == 0) return true;
    }
    return false;
}

fn addTree(
    io: Io,
    arena: mem.Allocator,
    ifd: i32,
    watches: *std.AutoHashMapUnmanaged(i32, WatchEntry),
    service: Bytes,
    rule_idx: usize,
    root_path: Bytes,
    cur_path: Bytes,
    rel_prefix: Bytes,
    ignore_pats: []const Bytes,
    depth: u16,
) !void {
    if (depth > 32 or watches.count() >= max_watches) return;
    const zpath = try std.posix.toPosixPath(cur_path);
    const mask: u32 = linux.IN.CLOSE_WRITE | linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO;
    const rc = linux.inotify_add_watch(ifd, &zpath, mask);
    if (linux.errno(rc) != .SUCCESS) return;
    const wd: i32 = @intCast(rc);
    try watches.put(arena, wd, .{
        .service = service,
        .rule_idx = rule_idx,
        .root_path = root_path,
        .dir_path = cur_path,
        .rel_prefix = rel_prefix,
    });
    var dir = Dir.cwd().openDir(io, cur_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .directory) continue;
        const next_rel = if (rel_prefix.len == 0) try arena.dupe(u8, item.name) else try std.fs.path.join(arena, &.{ rel_prefix, item.name });
        if (ignored(next_rel, ignore_pats)) continue;
        const next_path = try std.fs.path.join(arena, &.{ cur_path, item.name });
        try addTree(io, arena, ifd, watches, service, rule_idx, root_path, next_path, next_rel, ignore_pats, depth + 1);
    }
}

pub const RunOpts = struct {
    project: Project,
    selected: std.StringHashMapUnmanaged(void),
    file_args: []const Bytes,
    env_file_args: []const Bytes,
    profile_args: []const Bytes,
    project_name: ?Bytes,
    quiet: bool,
    once: bool,
};

pub fn run(init: std.process.Init, opts: RunOpts) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    installSignals();
    const rc_fd = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    if (linux.errno(rc_fd) != .SUCCESS) return error.InotifyUnavailable;
    const ifd: i32 = @intCast(rc_fd);
    defer _ = linux.close(ifd);

    var watches: std.AutoHashMapUnmanaged(i32, WatchEntry) = .empty;
    var watched_rules: usize = 0;
    for (opts.project.order) |svc_name| {
        if (!opts.selected.contains(svc_name)) continue;
        const svc = opts.project.services.get(svc_name).?;
        for (svc.watch, 0..) |rule, ridx| {
            const root_path = Dir.cwd().realPathFileAlloc(io, rule.path, arena) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const st = Dir.cwd().statFile(io, root_path, .{}) catch continue;
            if (st.kind == .directory) {
                try addTree(io, arena, ifd, &watches, svc_name, ridx, root_path, root_path, "", rule.ignore, 0);
            } else {
                const parent = std.fs.path.dirname(root_path) orelse continue;
                try addTree(io, arena, ifd, &watches, svc_name, ridx, root_path, parent, "", rule.ignore, 32);
            }
            watched_rules += 1;
        }
    }
    if (watched_rules == 0) return error.NoWatchRules;
    if (!opts.quiet) std.debug.print("Watching {d} rule(s) across {d} directory(s)\n", .{ watched_rules, watches.count() });

    const Pending = struct {
        service: Bytes,
        rule_idx: usize,
        host_path: Bytes,
        rel_path: Bytes,
        deleted: bool,
    };

    var pfd = [_]linux.pollfd{.{ .fd = ifd, .events = linux.POLL.IN, .revents = 0 }};
    var buf: [16384]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (!stop_flag.load(.acquire)) {
        const prc = linux.poll(&pfd, 1, 200);
        if (linux.errno(prc) == .INTR) continue;
        if (linux.errno(prc) != .SUCCESS) return error.WatchPollFailed;
        if (prc == 0) continue;

        // Briefly coalesce rapid burst writes.
        try Io.sleep(io, .fromMilliseconds(50), .awake);
        var pending: std.ArrayList(Pending) = .empty;
        while (true) {
            const n_rc = linux.read(ifd, &buf, buf.len);
            if (linux.errno(n_rc) == .AGAIN or linux.errno(n_rc) == .INTR) break;
            if (linux.errno(n_rc) != .SUCCESS or n_rc == 0) break;
            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= n_rc) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[offset]));
                offset += @sizeOf(linux.inotify_event);
                const name_bytes = if (ev.len > 0 and offset + ev.len <= n_rc) mem.sliceTo(buf[offset .. offset + ev.len], 0) else "";
                offset += ev.len;
                const entry = watches.get(ev.wd) orelse continue;
                const svc = opts.project.services.get(entry.service).?;
                const rule = svc.watch[entry.rule_idx];
                const rel = if (name_bytes.len == 0)
                    entry.rel_prefix
                else if (entry.rel_prefix.len == 0)
                    try arena.dupe(u8, name_bytes)
                else
                    try std.fs.path.join(arena, &.{ entry.rel_prefix, name_bytes });
                const host_path = if (name_bytes.len == 0) entry.dir_path else try std.fs.path.join(arena, &.{ entry.dir_path, name_bytes });
                if (rel.len > 0 and ignored(rel, rule.ignore)) continue;
                if (ev.mask & linux.IN.ISDIR != 0 and ev.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) != 0) {
                    addTree(io, arena, ifd, &watches, entry.service, entry.rule_idx, entry.root_path, host_path, rel, rule.ignore, 0) catch {};
                }
                const deleted = (ev.mask & (linux.IN.DELETE | linux.IN.MOVED_FROM)) != 0;
                // Deduplicate identical host_path events in this batch (last event wins).
                var replaced = false;
                for (pending.items) |*p| {
                    if (eq(p.service, entry.service) and p.rule_idx == entry.rule_idx and eq(p.host_path, host_path)) {
                        p.deleted = deleted;
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) try pending.append(arena, .{
                    .service = entry.service,
                    .rule_idx = entry.rule_idx,
                    .host_path = host_path,
                    .rel_path = rel,
                    .deleted = deleted,
                });
            }
        }
        if (pending.items.len == 0) continue;

        var needs_restart = std.StringHashMapUnmanaged(void).empty;
        var needs_rebuild = std.StringHashMapUnmanaged(void).empty;
        for (pending.items) |p| {
            const svc = opts.project.services.get(p.service).?;
            const rule = svc.watch[p.rule_idx];
            switch (rule.action) {
                .rebuild => try needs_rebuild.put(arena, p.service, {}),
                .sync, .@"sync+restart" => {
                    const target_root = rule.target orelse {
                        try needs_rebuild.put(arena, p.service, {});
                        continue;
                    };
                    const container = svc.options.name orelse continue;
                    const dest = if (p.rel_path.len == 0) target_root else try std.fs.path.join(arena, &.{ target_root, p.rel_path });
                    if (p.deleted) {
                        var cmd = [_]Bytes{ "/proc/self/exe", "exec", container, "/bin/rm", "-rf", dest };
                        var child = std.process.spawn(io, .{ .argv = &cmd, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch continue;
                        _ = child.wait(io) catch {};
                    } else {
                        const st = Dir.cwd().statFile(io, p.host_path, .{}) catch continue;
                        if (st.kind == .directory) continue;
                        if (!opts.quiet) std.debug.print("sync {s}: {s} -> {s}\n", .{ p.service, p.rel_path, dest });
                        const dst_spec = try arena.print("{s}:{s}", .{ container, dest });
                        var cmd = [_]Bytes{ "/proc/self/exe", "cp", p.host_path, dst_spec };
                        var child = std.process.spawn(io, .{ .argv = &cmd, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit }) catch continue;
                        _ = child.wait(io) catch {};
                    }
                    if (rule.action == .@"sync+restart") try needs_restart.put(arena, p.service, {});
                },
            }
        }
        var rit = needs_restart.keyIterator();
        while (rit.next()) |svc_name| {
            if (needs_rebuild.contains(svc_name.*)) continue;
            if (!opts.quiet) std.debug.print("restart {s}\n", .{svc_name.*});
            try runSubCompose(io, arena, opts, &.{ "restart", svc_name.* });
        }
        var bit = needs_rebuild.keyIterator();
        while (bit.next()) |svc_name| {
            if (!opts.quiet) std.debug.print("rebuild {s}\n", .{svc_name.*});
            try runSubCompose(io, arena, opts, &.{ "up", "-d", "--build", "--force-recreate", svc_name.* });
        }
        if (opts.once) return 0;
    }
    return 0;
}

fn runSubCompose(io: Io, arena: mem.Allocator, opts: RunOpts, tail: []const Bytes) !void {
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.appendSlice(arena, &.{ "/proc/self/exe", "compose" });
    for (opts.file_args) |f| try argv.appendSlice(arena, &.{ "-f", f });
    for (opts.env_file_args) |ef| try argv.appendSlice(arena, &.{ "--env-file", ef });
    for (opts.profile_args) |pr| try argv.appendSlice(arena, &.{ "--profile", pr });
    if (opts.project_name) |pn| try argv.appendSlice(arena, &.{ "-p", pn });
    try argv.appendSlice(arena, tail);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore });
    if (!(try child.wait(io)).success()) return error.WatchActionFailed;
}
