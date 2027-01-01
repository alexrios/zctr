//! Static libcrun C API bindings for rootless container run, exec and state.
const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;
const Bytes = []const u8;

pub const version: Bytes = @import("build_options").crun_version;

const Context = opaque {};
const Container = opaque {};
const CrunError = opaque {};

extern fn libcrun_error_get_status(err: *CrunError) c_int;
extern fn libcrun_error_report_and_release(err: *?*CrunError) void;
extern fn libcrun_error_release(err: *?*CrunError) c_int;

extern fn libcrun_context_new(
    id: [*:0]const u8,
    state_root: [*:0]const u8,
    err: *?*CrunError,
) ?*Context;
extern fn libcrun_context_free(ctx: *Context) void;
extern fn libcrun_context_set_bundle(ctx: *Context, value: [*:0]const u8) void;
extern fn libcrun_context_set_console_socket(ctx: *Context, value: [*:0]const u8) void;
extern fn libcrun_context_set_pid_file(ctx: *Context, value: [*:0]const u8) void;
extern fn libcrun_context_set_listen_fds(ctx: *Context, listen_fds: c_int) void;
extern fn libcrun_context_set_detach(ctx: *Context, value: bool) void;
extern fn libcrun_context_set_force_no_cgroup(ctx: *Context, value: bool) void;
extern fn libcrun_context_set_no_new_keyring(ctx: *Context, value: bool) void;
extern fn libcrun_context_init_logging(
    ctx: *Context,
    log: [*:0]const u8,
    err: *?*CrunError,
) c_int;

extern fn libcrun_container_load_from_file(path: [*:0]const u8, err: *?*CrunError) ?*Container;
extern fn libcrun_container_free(container: *Container) void;
extern fn libcrun_container_run(
    ctx: *Context,
    container: *Container,
    options: c_uint,
    err: *?*CrunError,
) c_int;
extern fn libcrun_container_create(
    ctx: *Context,
    container: *Container,
    options: c_uint,
    err: *?*CrunError,
) c_int;
extern fn libcrun_container_start(
    ctx: *Context,
    id: [*:0]const u8,
    err: *?*CrunError,
) c_int;
extern fn libcrun_container_kill(
    ctx: *Context,
    id: [*:0]const u8,
    signal: [*:0]const u8,
    err: *?*CrunError,
) c_int;
extern fn libcrun_container_delete(
    ctx: *Context,
    id: [*:0]const u8,
    force: bool,
    err: *?*CrunError,
) c_int;
extern fn libcrun_container_state_json(
    ctx: *Context,
    id: [*:0]const u8,
    out: *?[*:0]u8,
    err: *?*CrunError,
) c_int;
extern fn libcrun_container_exec_json(
    ctx: *Context,
    id: [*:0]const u8,
    process_json: [*:0]const u8,
    err: *?*CrunError,
) c_int;

extern fn free(ptr: ?*anyopaque) void;
extern fn zctr_libcrun_ensure_cloned_binary() c_int;

pub fn ensureCloned() !void {
    if (zctr_libcrun_ensure_cloned_binary() < 0) return error.ContainerStartFailed;
}

fn dupeZ(arena: mem.Allocator, s: Bytes) ![:0]u8 {
    return arena.dupeSentinel(u8, s, 0);
}

fn newContext(
    arena: mem.Allocator,
    id: Bytes,
    bundle_path: Bytes,
    cgroupfs: bool,
    err_out: *?*CrunError,
) !*Context {
    std.debug.assert(id.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(bundle_path));
    const id_z = try dupeZ(arena, id);
    const root_raw = try std.fs.path.join(arena, &.{ bundle_path, "state" });
    const root_z = try dupeZ(arena, root_raw);
    const ctx = libcrun_context_new(id_z.ptr, root_z.ptr, err_out) orelse return error.RuntimeContextFailed;
    libcrun_context_set_force_no_cgroup(ctx, !cgroupfs);
    return ctx;
}

fn reportAndRelease(err_ptr: *?*CrunError) void {
    libcrun_error_report_and_release(err_ptr);
}

fn releaseOnly(err_ptr: *?*CrunError) void {
    if (err_ptr.* != null) _ = libcrun_error_release(err_ptr);
}

fn exitCode(rc: c_int) u8 {
    std.debug.assert(rc >= 0);
    if (rc <= 255) return @intCast(rc);
    return 125;
}

pub const RunOptions = struct {
    id: Bytes,
    bundle_path: Bytes,
    pid_file: Bytes,
    log_path: ?Bytes,
    detach: bool,
    cgroupfs: bool,
    keep_id: bool = false,
};

const CapHeader = extern struct { version: u32, pid: i32 };
const CapData = extern struct { effective: u32, permitted: u32, inheritable: u32 };
const linux_cap_version_3: u32 = 0x20080522;
const cap_sys_ptrace_bit: u32 = 1 << 19;

fn loadContainerForRun(cfg_path: [*:0]const u8, keep_id: bool, err: *?*CrunError) ?*Container {
    if (!keep_id) return libcrun_container_load_from_file(cfg_path, err);
    // Work around libcrun 1.32 make_container() -> set_init_dumpable(0) racing
    // with parent openat(/proc/<child>/{uid,gid}_map) in nested keep-id userns.
    var hdr = CapHeader{ .version = linux_cap_version_3, .pid = 0 };
    var data: [2]CapData = @splat(.{ .effective = 0, .permitted = 0, .inheritable = 0 });
    const saved = linux.errno(linux.syscall2(.capget, @intFromPtr(&hdr), @intFromPtr(&data))) == .SUCCESS and
        (data[0].effective & cap_sys_ptrace_bit) != 0;
    if (saved) {
        var masked = data;
        masked[0].effective &= ~cap_sys_ptrace_bit;
        _ = linux.syscall2(.capset, @intFromPtr(&hdr), @intFromPtr(&masked));
    }
    defer if (saved) {
        _ = linux.syscall2(.capset, @intFromPtr(&hdr), @intFromPtr(&data));
    };
    return libcrun_container_load_from_file(cfg_path, err);
}

pub fn run(arena: mem.Allocator, opts: RunOptions) !u8 {
    std.debug.assert(opts.id.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(opts.bundle_path));
    if (linux.errno(linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = true })) != .SUCCESS)
        return error.CloseRangeUnavailable;
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = try newContext(arena, opts.id, opts.bundle_path, opts.cgroupfs, &err);
    defer libcrun_context_free(ctx);

    const bundle_z = try dupeZ(arena, opts.bundle_path);
    const pid_z = try dupeZ(arena, opts.pid_file);
    libcrun_context_set_bundle(ctx, bundle_z.ptr);
    libcrun_context_set_pid_file(ctx, pid_z.ptr);
    libcrun_context_set_detach(ctx, opts.detach);
    if (opts.log_path) |log_path| {
        const log_z = try dupeZ(arena, log_path);
        if (libcrun_context_init_logging(ctx, log_z.ptr, &err) < 0) {
            reportAndRelease(&err);
            return error.ContainerStartFailed;
        }
    }

    const cfg_raw = try std.fs.path.join(arena, &.{ opts.bundle_path, "config.json" });
    const cfg_z = try dupeZ(arena, cfg_raw);
    const container = loadContainerForRun(cfg_z.ptr, opts.keep_id, &err) orelse {
        reportAndRelease(&err);
        return error.ContainerStartFailed;
    };
    defer libcrun_container_free(container);

    const rc = libcrun_container_run(ctx, container, 0, &err);
    if (rc < 0) {
        reportAndRelease(&err);
        return error.ContainerStartFailed;
    }
    return exitCode(rc);
}

pub fn stateJson(arena: mem.Allocator, bundle_path: Bytes, id: Bytes) !?Bytes {
    std.debug.assert(id.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(bundle_path));
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = newContext(arena, id, bundle_path, false, &err) catch return error.ContainerStateUnavailable;
    defer libcrun_context_free(ctx);

    const id_z = try dupeZ(arena, id);
    var out: ?[*:0]u8 = null;
    const rc = libcrun_container_state_json(ctx, id_z.ptr, &out, &err);
    if (rc < 0) {
        if (err) |e| {
            const status = libcrun_error_get_status(e);
            if (status == @backingInt(std.os.linux.E.NOENT)) return null;
        }
        return error.ContainerStateUnavailable;
    }
    const ptr = out orelse return error.ContainerStateUnavailable;
    defer free(ptr);
    return try arena.dupe(u8, mem.span(ptr));
}

pub const ExecOptions = struct {
    id: Bytes,
    bundle_path: Bytes,
    process_json: Bytes,
    detach: bool,
    cgroupfs: bool,
};

pub fn execJson(arena: mem.Allocator, opts: ExecOptions) !u8 {
    std.debug.assert(opts.id.len > 0);
    std.debug.assert(opts.process_json.len > 0);
    if (linux.errno(linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = true })) != .SUCCESS)
        return error.CloseRangeUnavailable;
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = try newContext(arena, opts.id, opts.bundle_path, opts.cgroupfs, &err);
    defer libcrun_context_free(ctx);
    libcrun_context_set_detach(ctx, opts.detach);
    libcrun_context_set_no_new_keyring(ctx, true);
    const id_z = try dupeZ(arena, opts.id);
    const proc_z = try dupeZ(arena, opts.process_json);
    const rc = libcrun_container_exec_json(ctx, id_z.ptr, proc_z.ptr, &err);
    if (rc < 0) {
        reportAndRelease(&err);
        return error.ContainerExecFailed;
    }
    return exitCode(rc);
}

fn newRootContext(
    arena: mem.Allocator,
    id: Bytes,
    state_root: Bytes,
    cgroupfs: bool,
    err_out: *?*CrunError,
) !*Context {
    std.debug.assert(id.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(state_root));
    const id_z = try dupeZ(arena, id);
    const root_z = try dupeZ(arena, state_root);
    const ctx = libcrun_context_new(id_z.ptr, root_z.ptr, err_out) orelse return error.RuntimeContextFailed;
    libcrun_context_set_force_no_cgroup(ctx, !cgroupfs);
    return ctx;
}

pub const CreateOptions = struct {
    id: Bytes,
    state_root: Bytes,
    bundle_path: Bytes,
    pid_file: ?Bytes = null,
    console_socket: ?Bytes = null,
    listen_fds: c_int = 0,
    cgroupfs: bool = false,
};

pub fn create(arena: mem.Allocator, opts: CreateOptions) !void {
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = try newRootContext(arena, opts.id, opts.state_root, opts.cgroupfs, &err);
    defer libcrun_context_free(ctx);

    const bundle_z = try dupeZ(arena, opts.bundle_path);
    libcrun_context_set_bundle(ctx, bundle_z.ptr);
    if (opts.pid_file) |pf| {
        const pf_z = try dupeZ(arena, pf);
        libcrun_context_set_pid_file(ctx, pf_z.ptr);
    }
    if (opts.console_socket) |cs| {
        const cs_z = try dupeZ(arena, cs);
        libcrun_context_set_console_socket(ctx, cs_z.ptr);
    }
    if (opts.listen_fds > 0) libcrun_context_set_listen_fds(ctx, opts.listen_fds);

    const cfg_raw = try std.fs.path.join(arena, &.{ opts.bundle_path, "config.json" });
    const cfg_z = try dupeZ(arena, cfg_raw);
    const container = libcrun_container_load_from_file(cfg_z.ptr, &err) orelse {
        reportAndRelease(&err);
        return error.ContainerCreateFailed;
    };
    defer libcrun_container_free(container);

    if (libcrun_container_create(ctx, container, 0, &err) < 0) {
        reportAndRelease(&err);
        return error.ContainerCreateFailed;
    }
}

pub fn start(arena: mem.Allocator, state_root: Bytes, id: Bytes, cgroupfs: bool) !void {
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = try newRootContext(arena, id, state_root, cgroupfs, &err);
    defer libcrun_context_free(ctx);
    const id_z = try dupeZ(arena, id);
    if (libcrun_container_start(ctx, id_z.ptr, &err) < 0) {
        reportAndRelease(&err);
        return error.ContainerStartFailed;
    }
}

pub fn stateJsonRoot(arena: mem.Allocator, state_root: Bytes, id: Bytes) !?Bytes {
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = newRootContext(arena, id, state_root, false, &err) catch return error.ContainerStateUnavailable;
    defer libcrun_context_free(ctx);

    const id_z = try dupeZ(arena, id);
    var out: ?[*:0]u8 = null;
    const rc = libcrun_container_state_json(ctx, id_z.ptr, &out, &err);
    if (rc < 0) {
        if (err) |e| {
            if (libcrun_error_get_status(e) == @backingInt(std.os.linux.E.NOENT)) return null;
        }
        reportAndRelease(&err);
        return error.ContainerStateUnavailable;
    }
    const ptr = out orelse return error.ContainerStateUnavailable;
    defer free(ptr);
    return try arena.dupe(u8, mem.span(ptr));
}

pub fn kill(arena: mem.Allocator, state_root: Bytes, id: Bytes, signal: Bytes) !void {
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = try newRootContext(arena, id, state_root, false, &err);
    defer libcrun_context_free(ctx);
    const id_z = try dupeZ(arena, id);
    const sig_z = try dupeZ(arena, signal);
    if (libcrun_container_kill(ctx, id_z.ptr, sig_z.ptr, &err) < 0) {
        reportAndRelease(&err);
        return error.ContainerKillFailed;
    }
}

pub fn delete(arena: mem.Allocator, state_root: Bytes, id: Bytes, force: bool) !void {
    var err: ?*CrunError = null;
    defer releaseOnly(&err);
    const ctx = try newRootContext(arena, id, state_root, false, &err);
    defer libcrun_context_free(ctx);
    const id_z = try dupeZ(arena, id);
    if (libcrun_container_delete(ctx, id_z.ptr, force, &err) < 0) {
        reportAndRelease(&err);
        return error.ContainerDeleteFailed;
    }
}
