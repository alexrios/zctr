//! Parse global options once. Command names in diagnostics come exclusively
//! from the public index. Workload argv, paths and environment stay private.
const std = @import("std");
const Bytes = []const u8;
const Options = @import("options.zig");
const eq = Options.eq;
const help = @import("help.zig");
const shim = @import("docker_shim.zig");
const Cli = @This();

debug: bool = false,
quiet: bool = false,
json: bool = false,
config: ?Bytes = null,
command: ?Bytes = null,
help_path: ?[]const Bytes = null,
shim_push_tag: ?Bytes = null,
shim_flavor: ?shim.Flavor = null,

pub fn parse(self: *Cli, init: std.process.Init) ![]const Bytes {
    const arena = init.arena.allocator();
    const raw = try init.minimal.args.toSlice(arena);
    if (raw.len == 0) return error.Usage;
    var argv = try arena.alloc(Bytes, raw.len + 1);
    for (raw, 0..) |arg, n| argv[n] = arg;
    var args = argv[1..raw.len];
    if (std.meta.stringToEnum(shim.Flavor, std.fs.path.basename(raw[0]))) |flavor| {
        self.shim_flavor = flavor;
        const tr = try shim.translateFor(arena, flavor, args);
        self.shim_push_tag = tr.push_tag;
        args = @constCast(tr.args);
    } else if (args.len > 0) {
        if (std.meta.stringToEnum(shim.Flavor, args[0])) |flavor| {
            const is_help = args.len == 2 and (eq(args[1], "--help") or eq(args[1], "-h"));
            if (!is_help) {
                self.shim_flavor = flavor;
                const tr = try shim.translateFor(arena, flavor, args[1..]);
                self.shim_push_tag = tr.push_tag;
                args = @constCast(tr.args);
            }
        }
    }
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--debug")) {
            self.debug = true;
        } else if (eq(a, "--quiet") or eq(a, "-q")) {
            self.quiet = true;
        } else if (try Options.value(args, &i, "--diagnostics")) |v| {
            if (!eq(v, "json") and !eq(v, "text")) return error.InvalidDiagnosticFormat;
            self.json = eq(v, "json");
        } else if (try Options.value(args, &i, "--config")) |v| {
            self.config = v;
        } else break;
    }
    args = args[i..];
    if (args.len == 0) return error.Usage;
    if (eq(args[0], "--version")) args[0] = "version";
    if (help.public(args[0])) self.command = args[0];
    if (eq(args[0], "compose")) {
        var index: usize = 1;
        while (index < args.len) : (index += 1) {
            _ = try Options.value(args, &index, "--file") orelse try Options.value(args, &index, "-f") orelse
                try Options.value(args, &index, "--env-file") orelse try Options.value(args, &index, "--profile") orelse
                try Options.value(args, &index, "--project-name") orelse try Options.value(args, &index, "-p") orelse break;
        }
        if (index > 1 and index < args.len) {
            const rest = try arena.alloc(Bytes, args.len - index + 1);
            rest[0] = "compose";
            @memcpy(rest[1..], args[index..]);
            if (help.requested(rest)) |path| {
                self.help_path = path;
                return args;
            }
        }
    }
    if (help.requested(args)) |path| {
        self.help_path = path;
        return args;
    }
    if (args.len >= 2) {
        if (help.resolve(args[0], args[1])) |name| {
            args = args[1..];
            args[0] = name;
            self.command = name;
        }
    }
    if (args.len >= 2 and eq(args[0], "pull") and (eq(args[1], "-q") or eq(args[1], "--quiet"))) {
        self.quiet = true;
        args = args[1..];
        args[0] = "pull";
    }
    if (self.quiet) {
        const listing = eq(args[0], "images") or eq(args[0], "ps") or (args.len >= 2 and (eq(args[0], "network") or eq(args[0], "volume")) and eq(args[1], "ls"));
        if (listing) {
            for (args[1..]) |a| if (eq(a, "-q") or eq(a, "--quiet") or eq(a, "--json") or eq(a, "--format") or std.mem.startsWith(u8, a, "--format=")) return args;
            argv[raw.len] = "-q";
            args = argv[raw.len - args.len ..];
        }
    }
    return args;
}

pub fn failure(self: Cli, init: std.process.Init, err: anyerror) void {
    if (self.json) {
        const message = std.json.Stringify.valueAlloc(init.arena.allocator(), .{
            .level = "error",
            .command = self.command,
            .@"error" = @errorName(err),
            .exit_code = 125,
            .hint = hint(err),
        }, .{}) catch return;
        std.debug.print("{s}\n", .{message});
    } else if (err == error.Usage) {
        const path: []const Bytes = if (self.command) |cmd| &.{cmd} else &.{};
        _ = help.show(init, path, .stderr()) catch {};
    } else if (err != error.OverlaySetupFailed) {
        if (self.debug) {
            if (hint(err)) |message| std.debug.print("zctr: {s}\n", .{message});
        }
        std.debug.print("zctr: {s}\n", .{@errorName(err)});
    }
}

fn hint(err: anyerror) ?Bytes {
    return switch (err) {
        error.Usage, error.UnknownCommand => "Run zctr help COMMAND to see usage.",
        error.InvalidFilter, error.InvalidSortField, error.InvalidFormat => "Check the supported fields with --help.",
        error.InvalidConfig => "Check JSON keys and types in the file reported by zctr config path.",
        error.UnsafeConfig => "Use a regular configuration file owned by this account without group or other write permission.",
        error.RequiresUnprivilegedUser => "Run as a regular Linux user.",
        error.ImageNotCached => "Pull or build the image in this user's cache first.",
        error.ContainerNotFound => "Use zctr ps -a to check names and IDs.",
        error.PastaRequired => "Install pasta from passt or choose --network=none.",
        error.DependencyNeedsHealthCheck => "Define a probe for each service_healthy dependency.",
        error.ServiceUnhealthy => "Inspect the service command, health check and logs.",
        else => null,
    };
}

pub fn trace(self: Cli, phase: Bytes, elapsed: i64, code: ?u8) void {
    if (!self.debug) return;
    const name = self.command orelse "unknown";
    if (self.json) {
        std.debug.print("{{\"level\":\"debug\",\"command\":\"{s}\",\"phase\":\"{s}\",\"elapsed_ms\":{d}}}\n", .{ name, phase, elapsed });
    } else {
        std.debug.print("zctr: debug command={s} phase={s} elapsed_ms={d}", .{ name, phase, elapsed });
        if (code) |n| std.debug.print(" exit_code={d}", .{n});
        std.debug.print("\n", .{});
    }
}

pub fn silent(init: std.process.Init) bool {
    return eq(init.environ_map.get("ZCTR_QUIET") orelse "", "1");
}
