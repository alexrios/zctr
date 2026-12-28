//! Update image metadata without leaking build-only arguments into Env.
const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;
const syntax = @import("buildsyntax.zig");
const image = @import("image.zig");
const Options = @import("options.zig");
const policy = @import("policy.zig");
const eq = Options.eq;
const Value = std.json.Value;

fn object(arena: mem.Allocator, input: ?Value) !Value {
    if (input) |v| if (v != .null) {
        if (v != .object) return error.InvalidImageConfiguration;
        return .{ .object = try v.object.clone(arena) };
    };
    return .{ .object = .empty };
}

fn health(arena: mem.Allocator, vars: syntax.Vars, text: Bytes) !image.Health {
    if (std.ascii.eqlIgnoreCase(text, "NONE")) return .{ .Test = &.{"NONE"} };
    var hc = image.Health{};
    var raw = text;
    while (mem.startsWith(u8, raw, "--")) {
        const pair = syntax.first(raw);
        raw = pair[1];
        const opt = mem.cutScalar(u8, pair[0], '=') orelse return error.InvalidHealthOption;
        const v = try syntax.expand(arena, vars, opt[1]);
        if (eq(opt[0], "--interval")) hc.Interval = try policy.duration(v) else if (eq(opt[0], "--timeout")) hc.Timeout = try policy.duration(v) else if (eq(opt[0], "--start-period")) hc.StartPeriod = if (eq(v, "0s")) 0 else try policy.duration(v) else if (eq(opt[0], "--start-interval")) hc.StartInterval = try policy.duration(v) else if (eq(opt[0], "--retries")) {
            hc.Retries = std.fmt.parseInt(u32, v, 10) catch return error.InvalidHealthRetries;
            if (hc.Retries == 0) return error.InvalidHealthRetries;
        } else return error.InvalidHealthOption;
    }
    const pair = syntax.first(raw);
    if (!std.ascii.eqlIgnoreCase(pair[0], "CMD") or pair[1].len == 0) return error.InvalidHealthCommand;
    hc.Test = if (pair[1][0] == '[') try mem.concat(arena, Bytes, &.{ &.{"CMD"}, try syntax.jsonArgs(arena, pair[1]) }) else try arena.dupe(Bytes, &.{ "CMD-SHELL", pair[1] });
    _ = try (policy.Overrides{}).resolve(arena, .{ .Healthcheck = hc });
    return hc;
}

pub fn apply(arena: mem.Allocator, defaults: *image.Defaults, vars: syntax.Vars, line: syntax.Line, inherited_cmd: bool) !void {
    const raw = line.value;
    switch (line.op) {
        .ENV => {
            var env: syntax.Vars = .empty;
            try syntax.importEnv(arena, &env, defaults.Env orelse &.{});
            const args = try syntax.words(arena, vars, raw);
            if (args.len == 0) return error.InvalidEnvironment;
            if (mem.findScalar(u8, args[0], '=') == null) {
                if (args.len < 2 or !syntax.nameValid(args[0])) return error.InvalidEnvironment;
                try env.put(arena, args[0], try mem.join(arena, " ", args[1..]));
            } else for (args) |arg| {
                const pair = mem.cutScalar(u8, arg, '=') orelse return error.InvalidEnvironment;
                if (!syntax.nameValid(pair[0])) return error.InvalidEnvironment;
                try env.put(arena, pair[0], pair[1]);
            }
            defaults.Env = try syntax.env(arena, env);
        },
        .LABEL => {
            var labels = try object(arena, defaults.Labels);
            for (try syntax.words(arena, vars, raw)) |arg| {
                const pair = mem.cutScalar(u8, arg, '=') orelse return error.InvalidLabel;
                if (pair[0].len == 0) return error.InvalidLabel;
                try labels.object.put(arena, pair[0], .{ .string = pair[1] });
            }
            defaults.Labels = labels;
        },
        .EXPOSE => {
            var ports = try object(arena, defaults.ExposedPorts);
            for (try syntax.words(arena, vars, raw)) |arg| {
                const pair = mem.cutScalar(u8, arg, '/');
                const n = std.fmt.parseInt(u16, if (pair) |v| v[0] else arg, 10) catch return error.InvalidPort;
                const protocol = if (pair) |v| v[1] else "tcp";
                if (n == 0 or (!eq(protocol, "tcp") and !eq(protocol, "udp"))) return error.InvalidPort;
                try ports.object.put(arena, try arena.print("{d}/{s}", .{ n, protocol }), .{ .object = .empty });
            }
            defaults.ExposedPorts = ports;
        },
        .VOLUME => {
            var volumes = try object(arena, defaults.Volumes);
            const paths = try syntax.paths(arena, vars, raw);
            if (paths.len == 0) return error.InvalidVolume;
            for (paths) |path| {
                try @import("volumes.zig").checkDestination(path);
                try volumes.object.put(arena, path, .{ .object = .empty });
            }
            defaults.Volumes = volumes;
        },
        .WORKDIR, .USER, .STOPSIGNAL => {
            const args = try syntax.words(arena, vars, raw);
            if (args.len != 1 or args[0].len == 0) return error.InvalidInstructionArgument;
            if (line.op == .WORKDIR) {
                defaults.WorkingDir = try syntax.path(arena, cwd(defaults.*), args[0]);
            } else if (line.op == .USER) defaults.User = args[0] else {
                _ = try Options.signal(args[0]);
                defaults.StopSignal = args[0];
            }
        },
        .CMD => defaults.Cmd = try syntax.command(arena, defaults.Shell, raw),
        .ENTRYPOINT => {
            defaults.Entrypoint = try syntax.command(arena, defaults.Shell, raw);
            if (inherited_cmd) defaults.Cmd = null;
        },
        .SHELL => {
            const shell = try syntax.jsonArgs(arena, raw);
            if (shell.len == 0 or shell[0].len == 0) return error.InvalidShell;
            defaults.Shell = shell;
        },
        .HEALTHCHECK => defaults.Healthcheck = try health(arena, vars, raw),
        else => return error.InvalidInstruction,
    }
}

pub fn cwd(defaults: image.Defaults) Bytes {
    const workdir = defaults.WorkingDir orelse "/";
    return if (workdir.len == 0) "/" else workdir;
}

test "health, labels, environment, exposed ports and inherited commands" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const arena = temp.allocator();
    var d = image.Defaults{ .Cmd = &.{"old"} };
    const lines = try syntax.parse(arena, "ENV KEY=\"a value\"\nLABEL app=demo\nEXPOSE 8080 443/udp\nHEALTHCHECK --interval=5s CMD true\nENTRYPOINT [\"/start\"]");
    for (lines) |line| try apply(arena, &d, .empty, line, true);
    try std.testing.expectEqualStrings("KEY=a value", d.Env.?[0]);
    try std.testing.expect(d.Cmd == null and d.ExposedPorts.?.object.contains("8080/tcp"));
    try std.testing.expectEqual(@as(u64, 5000000000), d.Healthcheck.?.Interval.?);
}
