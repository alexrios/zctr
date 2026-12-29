//! One-shot Compose reconciliation. Resource ownership comes from durable
//! metadata, never a container name prefix. Readers do not hold project locks
//! while following logs or executing an interactive command.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const Bytes = []const u8;
const mem = std.mem;
const List = std.ArrayList(Bytes);
const Project = @import("composefile.zig");
const Runtime = @import("containers.zig");
const Options = @import("options.zig");
const files = @import("files.zig");
const engine = @import("engine.zig");
const image = @import("image.zig");
const eq = Options.eq;
const Compose = @This();
const Command = enum { up, down, start, stop, restart, ps, logs, exec, build, pull, watch, config };
const Existing = struct { entry: Runtime.Entry, spec: Options.Spec };
const Selection = std.StringHashMapUnmanaged(void);

const Flags = struct {
    cmd: Command,
    files: List = .empty,
    env_files: List = .empty,
    profiles: List = .empty,
    name: ?Bytes = null,
    args: []const Bytes = &.{},
    chosen: Selection = .empty,
    detached: bool = false,
    wait: bool = false,
    timeout: u32 = 60,
    build: bool = false,
    no_build: bool = false,
    no_cache: bool = false,
    no_up: bool = false,
    once: bool = false,
    recreate: bool = false,
    remove_orphans: bool = false,
    volumes: bool = false,
    json: bool = false,
    quiet: bool = false,
    services: bool = false,
    follow: bool = false,
    tail: ?Bytes = null,

    fn parse(arena: mem.Allocator, args: []const Bytes) !Flags {
        var i: usize = 0;
        var out = Flags{ .cmd = .config };
        while (i < args.len) : (i += 1) {
            if (try Options.value(args, &i, "--file") orelse try Options.value(args, &i, "-f")) |v| {
                try out.files.append(arena, v);
            } else if (try Options.value(args, &i, "--env-file")) |v| {
                try out.env_files.append(arena, v);
            } else if (try Options.value(args, &i, "--profile")) |v| {
                try out.profiles.append(arena, v);
            } else if (try Options.value(args, &i, "--project-name") orelse try Options.value(args, &i, "-p")) |v| {
                out.name = v;
            } else break;
        }
        if (i == args.len) return error.Usage;
        const cmd = std.meta.stringToEnum(Command, args[i]) orelse return error.UnknownComposeCommand;
        out.cmd = cmd;
        i += 1;
        if (cmd == .exec) {
            out.args = args[i..];
            return out;
        }
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (!mem.startsWith(u8, a, "-")) {
                if (cmd == .config or cmd == .down) return error.Usage;
                try out.chosen.put(arena, a, {});
            } else if (cmd == .up and (eq(a, "-d") or eq(a, "--detach"))) {
                out.detached = true;
            } else if (cmd == .up and eq(a, "--wait")) {
                out.detached = true;
                out.wait = true;
            } else if (cmd == .up and eq(a, "--build")) {
                out.build = true;
            } else if (cmd == .up and eq(a, "--no-build")) {
                out.no_build = true;
            } else if (cmd == .up and eq(a, "--force-recreate")) {
                out.recreate = true;
            } else if (cmd == .build and eq(a, "--no-cache")) {
                out.no_cache = true;
            } else if (cmd == .watch and eq(a, "--no-up")) {
                out.no_up = true;
            } else if (cmd == .watch and eq(a, "--once")) {
                out.once = true;
            } else if (cmd == .watch and (eq(a, "--quiet") or eq(a, "-q"))) {
                out.quiet = true;
            } else if ((cmd == .down or cmd == .up) and eq(a, "--remove-orphans")) {
                out.remove_orphans = true;
            } else if (cmd == .down and (eq(a, "-v") or eq(a, "--volumes"))) {
                out.volumes = true;
            } else if ((cmd == .config or cmd == .ps) and (eq(a, "--json") or eq(a, "--format=json"))) {
                out.json = true;
            } else if ((cmd == .config or cmd == .ps) and (eq(a, "--quiet") or eq(a, "-q"))) {
                out.quiet = true;
            } else if (cmd == .config and eq(a, "--services")) {
                out.services = true;
            } else if (cmd == .logs and (eq(a, "-f") or eq(a, "--follow"))) {
                out.follow = true;
            } else if (cmd == .logs) {
                out.tail = try Options.value(args, &i, "--tail") orelse return error.Usage;
            } else if (cmd == .up) {
                const value = try Options.value(args, &i, "--wait-timeout") orelse return error.Usage;
                out.timeout = std.fmt.parseInt(u32, value, 10) catch return error.InvalidWaitTimeout;
                if (out.timeout == 0 or out.timeout > 86400) return error.InvalidWaitTimeout;
            } else return error.Usage;
        }
        if (out.build and out.no_build) return error.Usage;
        return out;
    }
};

project: Project,
flags: Flags,
runtime: *Runtime,
existing: std.StringArrayHashMapUnmanaged(Existing) = .empty,
selected: Selection = .empty,

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const flags = try Flags.parse(arena, args);
    const project = try Project.loadMulti(init, .{
        .files = flags.files.items,
        .env_files = flags.env_files.items,
        .profiles = flags.profiles.items,
        .project_name = flags.name,
    });
    if (flags.cmd == .config) return config(init, project, flags);
    var runtime = try Runtime.open(init);
    defer runtime.close();
    var self = Compose{ .project = project, .flags = flags, .runtime = &runtime };
    if (flags.cmd == .exec) return self.exec();
    var targets = flags.chosen.keyIterator();
    if (flags.chosen.count() == 0) {
        for (project.order) |name| {
            const svc = project.services.get(name).?;
            if (svc.active) try self.select(name);
        }
    } else while (targets.next()) |name| try self.select(name.*);
    if (flags.cmd == .watch) {
        if (!flags.no_up) {
            const saved_cmd = self.flags.cmd;
            self.flags.cmd = .up;
            self.flags.detached = true;
            defer self.flags.cmd = saved_cmd;
            const dir = try files.private(init.io, .cwd(), try std.fs.path.join(arena, &.{ try files.base(init, .data), "projects" }));
            defer dir.close(init.io);
            const lock = try dir.createFile(init.io, project.owner, .{ .truncate = false, .lock = .exclusive, .permissions = .fromMode(0o600) });
            defer lock.close(init.io);
            try self.scan();
            _ = try self.prepare();
            try self.up();
        }
        return @import("compose_watch.zig").run(init, .{
            .project = project,
            .selected = self.selected,
            .file_args = flags.files.items,
            .env_file_args = flags.env_files.items,
            .profile_args = flags.profiles.items,
            .project_name = flags.name,
            .quiet = flags.quiet,
            .once = flags.once,
        });
    }
    const follow = flags.cmd == .up and !flags.detached;
    {
        const dir = try files.private(init.io, .cwd(), try std.fs.path.join(arena, &.{ try files.base(init, .data), "projects" }));
        defer dir.close(init.io);
        const lock = try dir.createFile(init.io, project.owner, .{ .truncate = false, .lock = .exclusive, .permissions = .fromMode(0o600) });
        defer lock.close(init.io);
        try self.scan();
        if (flags.cmd != .ps and flags.cmd != .logs and flags.cmd != .up) try self.orphans();
        switch (flags.cmd) {
            .build, .pull => return self.prepare(),
            .ps => return self.ps(),
            .logs => {},
            .up => {
                _ = try self.prepare();
                try self.orphans();
                try self.up();
            },
            .down => {
                try self.stop(true);
                try self.clean();
                project.cleanResources();
            },
            .stop => try self.stop(false),
            .start, .restart => {
                if (flags.cmd == .restart) try self.stop(false);
                try self.start();
            },
            else => unreachable,
        }
    }
    if (follow or flags.cmd == .logs) return self.logs(follow);
    return 0;
}

fn config(init: std.process.Init, project: Project, flags: Flags) !u8 {
    if (flags.quiet) return 0;
    if (flags.services) {
        for (project.order) |name| {
            if (project.services.get(name).?.active) _ = try files.stdout(init, "{s}\n", .{name});
        }
        return 0;
    }
    var doc = project.doc;
    try doc.object.put(project.arena, "name", .{ .string = project.name });
    const services = doc.object.get("services").?.object;
    for (services.values()) |*service| {
        if (service.object.getPtr("environment")) |env| try redact(project.arena, env);
        if (service.object.getPtr("build")) |b| if (b.* == .object) {
            if (b.object.getPtr("args")) |args| try redact(project.arena, args);
        };
    }
    if (doc.object.getPtr("secrets")) |secs| if (secs.* == .object) {
        for (secs.object.values()) |*sv| {
            if (sv.* == .object) {
                if (sv.object.getPtr("environment")) |ev| ev.* = .{ .string = "<redacted>" };
            }
        }
    };
    return files.json(init, doc);
}

fn redact(arena: mem.Allocator, value: *std.json.Value) !void {
    if (value.* == .object) {
        for (value.object.values()) |*item| item.* = .{ .string = "<redacted>" };
    } else if (value.* == .array) {
        for (value.array.items) |*item| {
            const pair = mem.cutScalar(u8, item.string, '=');
            item.* = .{ .string = try arena.print("{s}=<redacted>", .{if (pair) |kv| kv[0] else item.string}) };
        }
    }
}

fn select(self: *Compose, name: Bytes) anyerror!void {
    const service = self.project.services.get(name) orelse return error.UnknownService;
    if ((try self.selected.getOrPut(self.project.arena, name)).found_existing) return;
    if (self.flags.cmd == .up or self.flags.cmd == .start or self.flags.cmd == .watch) for (service.needs) |dep| try self.select(dep.service);
}

fn scan(self: *Compose) !void {
    const r = self.runtime;
    const lock = try r.guard();
    defer lock.close(r.init.io);
    self.existing.clearRetainingCapacity();
    for (try r.scan()) |entry| {
        const def = r.definition(entry.id) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const meta = def.spec.project orelse continue;
        if (!eq(meta.owner, self.project.owner)) continue;
        if (self.existing.contains(meta.service)) return error.DuplicateProjectService;
        try self.existing.put(r.arena, meta.service, .{ .entry = entry, .spec = def.spec });
    }
}

fn orphans(self: *Compose) !void {
    for (self.existing.keys(), self.existing.values()) |name, item| {
        if (self.project.services.contains(name)) continue;
        if (self.flags.remove_orphans) {
            _ = try self.runtime.control(item.entry.id, .{ .stop = null });
            _ = try self.runtime.control(item.entry.id, .{ .remove = .{ .force = false } });
        } else std.debug.print("zctr: orphan service {s} retained (use --remove-orphans)\n", .{name});
    }
}

fn prepare(self: *Compose) !u8 {
    const init = self.project.init;
    for (self.project.order) |name| {
        if (!self.selected.contains(name)) continue;
        const service = self.project.services.get(name).?;
        if (self.flags.cmd == .pull) {
            if (service.explicit_image) _ = try @import("distribution.zig").run(init, "pull", &.{service.options.target});
            continue;
        }
        if (service.build) |args| {
            var build = self.flags.build or self.flags.cmd == .build or service.force_build;
            if (!build and !self.flags.no_build) {
                var local = try image.Store.open(init, service.options.target, .never);
                defer local.close();
                if (local.resolve()) |_| {} else |err| switch (err) {
                    error.ImageNotCached => build = true,
                    else => return err,
                }
            }
            if (build) {
                const params = if (self.flags.no_cache) try mem.concat(self.project.arena, Bytes, &.{ &.{"--no-cache"}, args }) else args;
                _ = try @import("builder.zig").run(init, params);
            }
        }
        if (self.flags.cmd == .up) {
            const selected = self.project.services.getPtr(name).?;
            var store = try image.Store.open(init, service.options.target, if (service.build != null) .never else service.options.policy);
            defer store.close();
            const img = try store.resolve();
            selected.options.spec.digest = img.digest;
            selected.options.policy = .never;
            // Validate the effective image command and startup conditions
            // before deciding whether an existing service needs replacement.
            var test_options = selected.options;
            try test_options.resolve(init, img.defaults);
            try @import("users.zig").select(init, &test_options.spec, test_options.user == null);
            for (self.project.services.values()) |dependent| for (dependent.needs) |dep| {
                if (!self.selected.contains(dependent.name)) continue;
                if (eq(dep.service, name) and dep.condition == .service_healthy and test_options.spec.health == null) return error.DependencyNeedsHealthCheck;
            };
        }
    }
    return 0;
}

const networks = @import("networks.zig");
const volumes = @import("volumes.zig");
const health = @import("health.zig");
const Terminal = @import("terminal.zig");

fn resources(self: *Compose) !void {
    const r = self.runtime;
    const lock = try r.guard();
    defer lock.close(r.init.io);
    for (self.project.networks.values()) |net| try networks.projectCreate(r, net.name, self.project.owner, net.internal, net.ipv6);
    for (self.project.volumes.values()) |name| try volumes.projectCreate(r.init, name, self.project.owner);
}

fn clean(self: *Compose) !void {
    const r = self.runtime;
    const lock = try r.guard();
    defer lock.close(r.init.io);
    try networks.projectRemove(r, self.project.owner);
    if (self.flags.volumes) try volumes.projectRemove(r, self.project.owner);
}

fn waitFor(self: *Compose, name: Bytes, condition: Project.Condition) !void {
    const item = self.existing.get(name) orelse return error.ServiceNotCreated;
    const id = item.entry.id;
    const io = self.project.init.io;
    const since = Io.Clock.awake.now(io);
    errdefer std.debug.print("zctr: service {s} did not reach {s}\n", .{ name, @tagName(condition) });
    const dir = try self.runtime.dir.openDir(io, id, .{ .follow_symlinks = false });
    defer dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var current = self.runtime.*;
    current.arena = scratch.allocator();
    current.init.arena = &scratch;
    while (true) {
        _ = scratch.reset(.retain_capacity);
        const active = try current.active(dir, id);
        if (condition == .service_completed_successfully) {
            if (!active) {
                if ((try current.readStatus(id)).exit_code == 0) return;
                return error.DependencyFailed;
            }
        } else {
            if (!active) return error.ServiceExited;
            if (condition == .service_started) return;
            if (item.spec.health == null) return error.DependencyNeedsHealthCheck;
            switch ((try health.read(&current, id)).status) {
                .healthy => return,
                .unhealthy => return error.ServiceUnhealthy,
                .starting => {},
            }
        }
        if (since.durationTo(Io.Clock.awake.now(io)).toSeconds() >= self.flags.timeout) return error.ServiceWaitTimeout;
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
}

fn startOne(self: *Compose, name: Bytes) !void {
    const item = self.existing.getPtr(name) orelse return error.ServiceNotCreated;
    if ((try self.runtime.lookup(item.entry.id)).active) return;
    const svc = self.project.services.get(name).?;
    try self.project.stageResources(svc);
    for (svc.needs) |dep| try self.waitFor(dep.service, dep.condition);
    _ = try engine.start(self.project.init, item.entry.id, false);
}

fn up(self: *Compose) !void {
    const r = self.runtime;
    const created = try r.arena.alloc(Bytes, self.selected.count());
    var count: usize = 0;
    errdefer {
        while (count != 0) {
            count -= 1;
            _ = r.control(created[count], .{ .remove = .{ .force = true } }) catch |err| {
                std.debug.print("zctr: failed to roll back {s}: {s}\n", .{ created[count], @errorName(err) });
            };
        }
        self.clean() catch |err| std.debug.print("zctr: failed to clean up project networks: {s}\n", .{@errorName(err)});
    }
    try self.resources();
    for (self.project.order) |name| {
        if (!self.selected.contains(name)) continue;
        errdefer std.debug.print("zctr: failed to start service {s}\n", .{name});
        const service = self.project.services.get(name).?;
        const spec = service.options.spec;
        if (self.existing.get(name)) |old| {
            if (!self.flags.recreate and eq(old.spec.project.?.hash, spec.project.?.hash) and eq(old.spec.digest orelse "", spec.digest.?)) {
                try self.startOne(name);
                continue;
            }
            for (service.needs) |dep| try self.waitFor(dep.service, dep.condition);
            _ = try r.control(old.entry.id, .{ .stop = null });
            _ = try r.control(old.entry.id, .{ .remove = .{ .force = false } });
        }
        try self.project.stageResources(service);
        var id: Bytes = undefined;
        _ = try engine.launchOptions(self.project.init, service.options, true, &id);
        created[count] = id;
        count += 1;
        const def = try r.definition(id);
        try self.existing.put(r.arena, name, .{ .entry = try r.lookup(id), .spec = def.spec });
        try self.startOne(name);
    }
    if (self.flags.wait) for (self.project.order) |name| {
        if (!self.selected.contains(name)) continue;
        var condition: Project.Condition = if (self.existing.get(name).?.spec.health != null) .service_healthy else .service_started;
        for (self.project.services.values()) |service| {
            if (!self.selected.contains(service.name)) continue;
            for (service.needs) |dep| {
                if (eq(dep.service, name) and dep.condition == .service_completed_successfully) condition = .service_completed_successfully;
            }
        }
        try self.waitFor(name, condition);
    };
}

fn start(self: *Compose) !void {
    for (self.project.order) |name| {
        if (self.selected.contains(name)) try self.startOne(name);
    }
}

fn stop(self: *Compose, remove: bool) !void {
    var index = self.project.order.len;
    while (index != 0) {
        index -= 1;
        const name = self.project.order[index];
        if (!self.selected.contains(name)) continue;
        const item = self.existing.get(name) orelse continue;
        const entry = try self.runtime.lookup(item.entry.id);
        if (entry.active) try self.runtime.stop(entry, entry.info.stop_timeout);
        if (remove) _ = try self.runtime.control(entry.id, .{ .remove = .{ .force = false } });
    }
}

fn ps(self: *Compose) !u8 {
    const r = self.runtime;
    const Row = struct {
        service: Bytes,
        name: Bytes,
        id: Bytes,
        image: Bytes,
        state: Bytes,
        health: ?Bytes,
        exit_code: ?u8,
        ports: []const @import("network.zig").Port,
    };
    var rows: std.ArrayList(Row) = .empty;
    if (!self.flags.quiet and !self.flags.json) _ = try files.stdout(r.init, "SERVICE\tNAME\tSTATE\tHEALTH\tIMAGE\n", .{});
    for (self.project.order) |name| {
        if (!self.selected.contains(name)) continue;
        const item = self.existing.get(name) orelse continue;
        const entry = item.entry;
        if (self.flags.quiet) {
            _ = try files.stdout(r.init, "{s}\n", .{entry.id});
            continue;
        }
        const status = try r.readStatus(entry.id);
        const pause_file = try r.arena.print("{s}/paused", .{entry.id});
        const paused = entry.active and if (r.dir.access(r.init.io, pause_file, .{})) |_| true else |_| false;
        const row = Row{
            .service = name,
            .name = entry.info.name orelse "",
            .id = entry.id,
            .image = entry.info.image orelse "",
            .state = @import("control.zig").stateName(entry, status, paused),
            .exit_code = status.exit_code,
            .ports = item.spec.ports,
            .health = if (item.spec.health != null and entry.active) @tagName((try health.read(r, entry.id)).status) else null,
        };
        if (self.flags.json) try rows.append(r.arena, row) else _ = try files.stdout(r.init, "{s}\t{s}\t{s}\t{s}\t{s}\n", .{ row.service, row.name, row.state, row.health orelse "-", row.image });
    }
    if (self.flags.json) return files.json(r.init, rows.items);
    return 0;
}

fn exec(self: *Compose) !u8 {
    const args = self.flags.args;
    const arena = self.project.arena;
    var command: List = .empty;
    var interactive = Terminal.isTty();
    var tty = interactive;
    var i: usize = 0;
    while (i < args.len and mem.startsWith(u8, args[i], "-")) : (i += 1) {
        if (eq(args[i], "-T")) {
            tty = false;
        } else if (eq(args[i], "-i")) {
            interactive = true;
        } else if (eq(args[i], "-t") or eq(args[i], "-it")) {
            tty = true;
            interactive = true;
        } else return error.Usage;
    }
    if (args.len < i + 2) return error.Usage;
    if (!self.project.services.contains(args[i])) return error.UnknownService;
    try self.scan();
    const item = self.existing.get(args[i]) orelse return error.ServiceNotCreated;
    if (interactive) try command.append(arena, "-i");
    if (tty) try command.append(arena, "-t");
    try command.append(arena, item.entry.id);
    try command.appendSlice(arena, args[i + 1 ..]);
    return engine.exec(self.project.init, command.items);
}

fn logs(self: *Compose, foreground: bool) !u8 {
    const io = self.project.init.io;
    const arena = self.project.arena;
    const children = try arena.alloc(std.process.Child, self.selected.count());
    const fds = try arena.alloc(linux.pollfd, children.len + 1);
    var n: usize = 0;
    defer for (children[0..n], fds[1..][0..n]) |*child, fd| {
        child.kill(io);
        if (fd.fd >= 0) _ = linux.close(fd.fd);
    };
    for (self.project.order) |name| {
        if (!self.selected.contains(name)) continue;
        const item = self.existing.get(name) orelse continue;
        var args: List = .empty;
        try args.appendSlice(arena, &.{ "/proc/self/exe", "logs" });
        if (self.flags.follow or foreground) try args.append(arena, "-f");
        if (self.flags.tail) |tail| try args.appendSlice(arena, &.{ "--tail", tail });
        try args.append(arena, item.entry.id);
        children[n] = try std.process.spawn(io, .{ .argv = args.items, .stdin = .ignore });
        const rc = linux.pidfd_open(children[n].id.?, 0);
        if (linux.errno(rc) != .SUCCESS) {
            children[n].kill(io);
            return error.PidfdUnavailable;
        }
        fds[n + 1] = .{ .fd = @intCast(rc), .events = linux.POLL.IN };
        n += 1;
    }
    var term = try Terminal.open();
    defer term.close();
    fds[0] = .{ .fd = term.signals, .events = linux.POLL.IN };
    var remaining = n;
    var code: u8 = 0;
    while (remaining > 0) {
        switch (linux.errno(linux.poll(fds.ptr, @intCast(n + 1), -1))) {
            .INTR => continue,
            .SUCCESS => {},
            else => return error.RuntimeWaitFailed,
        }
        while (term.next()) |signal| {
            if (signal == .WINCH) continue;
            if (foreground) try self.stop(false);
            return 128 + @as(u8, @intCast(@backingInt(signal)));
        }
        for (children[0..n], fds[1..][0..n]) |*child, *fd| {
            if (fd.revents == 0) continue;
            const result = files.code(try child.wait(io));
            if (result != 0) code = result;
            _ = linux.close(fd.fd);
            fd.fd = -1;
            remaining -= 1;
        }
    }
    return code;
}
