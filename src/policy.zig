//! Translate image health metadata and CLI overrides once at creation.
const std = @import("std");
const image = @import("image.zig");
const time = @import("time.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const Bytes = []const u8;
const ms = std.time.ns_per_ms;

pub const Restart = struct {
    mode: enum { no, always, @"unless-stopped", @"on-failure" } = .no,
    limit: ?u32 = null,

    pub fn parse(raw: Bytes) !Restart {
        var parts = std.mem.splitScalar(u8, raw, ':');
        var out: Restart = .{};
        out.mode = std.meta.stringToEnum(@TypeOf(out.mode), parts.first()) orelse return error.InvalidRestartPolicy;
        if (parts.next()) |n| {
            if (out.mode != .@"on-failure" or parts.next() != null) return error.InvalidRestartPolicy;
            out.limit = std.fmt.parseInt(u32, n, 10) catch return error.InvalidRestartPolicy;
            if (out.limit == 0) return error.InvalidRestartPolicy;
        }
        return out;
    }

    pub fn retry(self: Restart, code: u8, count: u32) bool {
        if (self.mode == .no or (self.mode == .@"on-failure" and code == 0)) return false;
        return if (self.limit) |max| count < max else true;
    }

    pub fn delay(step: u32) u32 {
        return @min(@as(u32, 100) << @intCast(@min(step, 9)), 30_000);
    }
};

pub const Health = struct {
    argv: []const Bytes,
    interval_ms: u32,
    timeout_ms: u32,
    retries: u32,
    start_period_ms: u32,
    start_interval_ms: u32,
};

pub fn duration(raw: Bytes) !u64 {
    const n = time.durationMs(raw) catch return error.InvalidHealthDuration;
    if (n == 0 or n > 86400000) return error.InvalidHealthDuration;
    return n * ms;
}

fn millis(value: ?u64, default_ms: u32) !u32 {
    const ns = value orelse return default_ms;
    if (ns == 0) return default_ms;
    if (ns < ms or ns > 86400000 * ms) return error.InvalidHealthDuration;
    return @intCast(std.math.divCeil(u64, ns, ms) catch unreachable);
}

pub const Overrides = struct {
    disabled: bool = false,
    custom: bool = false,
    spec: image.Health = .{},

    pub fn parse(self: *Overrides, arena: std.mem.Allocator, args: []const Bytes, pos: *usize) !bool {
        const s = &self.spec;
        if (eq(args[pos.*], "--no-healthcheck")) {
            self.disabled = true;
            return true;
        } else if (try Options.value(args, pos, "--health-cmd")) |cmd| {
            s.Test = try arena.dupe(Bytes, &.{ "CMD-SHELL", cmd });
        } else if (try Options.value(args, pos, "--health-interval")) |v| {
            s.Interval = try duration(v);
        } else if (try Options.value(args, pos, "--health-start-period")) |v| {
            s.StartPeriod = if (eq(v, "0s")) 0 else try duration(v);
        } else if (try Options.value(args, pos, "--health-start-interval")) |v| {
            s.StartInterval = try duration(v);
        } else if (try Options.value(args, pos, "--health-timeout")) |v| {
            s.Timeout = try duration(v);
        } else if (try Options.value(args, pos, "--health-retries")) |v| {
            s.Retries = std.fmt.parseInt(u32, v, 10) catch return error.InvalidHealthRetries;
            if (s.Retries == 0) return error.InvalidHealthRetries;
        } else return false;
        self.custom = true;
        return true;
    }

    pub fn resolve(self: Overrides, arena: std.mem.Allocator, defaults: image.Defaults) !?Health {
        if (self.disabled) return if (self.custom) error.ConflictingHealthOptions else null;
        const base = defaults.Healthcheck orelse image.Health{};
        const spec = self.spec;
        const cmd = spec.Test orelse base.Test orelse &.{};
        if (cmd.len == 0 or eq(cmd[0], "NONE")) return if (self.custom) error.HealthCommandRequired else null;
        if (cmd.len < 2 or cmd[1].len == 0) return error.InvalidHealthCommand;
        const argv = if (eq(cmd[0], "CMD")) cmd[1..] else if (eq(cmd[0], "CMD-SHELL") and cmd.len == 2)
            try std.mem.concat(arena, Bytes, &.{ defaults.Shell orelse &.{ "/bin/sh", "-c" }, cmd[1..] })
        else
            return error.InvalidHealthCommand;
        for (argv) |a| if (std.mem.findScalar(u8, a, 0) != null) return error.InvalidHealthCommand;
        const retries = spec.Retries orelse base.Retries orelse 3;
        return .{
            .argv = argv,
            .interval_ms = try millis(spec.Interval orelse base.Interval, 30000),
            .timeout_ms = try millis(spec.Timeout orelse base.Timeout, 30000),
            .start_period_ms = try millis(spec.StartPeriod orelse base.StartPeriod, 0),
            .start_interval_ms = try millis(spec.StartInterval orelse base.StartInterval, 5000),
            .retries = if (retries == 0) 3 else retries,
        };
    }
};

test "restart policy, finite retries and bounded exponential delay" {
    const p = try Restart.parse("on-failure:2");
    try std.testing.expect(!p.retry(0, 0) and p.retry(1, 1) and !p.retry(1, 2));
    try std.testing.expectError(error.InvalidRestartPolicy, Restart.parse("always:2"));
    try std.testing.expectEqual(100, Restart.delay(0));
    try std.testing.expectEqual(200, Restart.delay(1));
    try std.testing.expectEqual(30000, Restart.delay(900));
}

test "health settings preserve image command and override intervals" {
    const settings = Overrides{ .spec = .{ .Interval = try duration("2s") }, .custom = true };
    const check = (try settings.resolve(std.testing.allocator, .{ .Healthcheck = .{ .Test = &.{ "CMD", "true" }, .Retries = 4 } })).?;
    try std.testing.expectEqual(2000, check.interval_ms);
    try std.testing.expectEqual(4, check.retries);
    try std.testing.expectEqualStrings("true", check.argv[0]);
    try std.testing.expectError(error.HealthCommandRequired, settings.resolve(std.testing.allocator, .{}));
}
