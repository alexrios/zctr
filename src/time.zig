//! Shared wall-clock parsing for logs, events and generated image metadata.
const std = @import("std");
const epoch = std.time.epoch;
const Bytes = []const u8;
const second = std.time.ns_per_s;

pub fn now(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.real.now(io).nanoseconds));
}

pub fn format(buf: *[30]u8, ns: u64) Bytes {
    const date = epoch.EpochSeconds{ .secs = ns / second };
    const year = date.getEpochDay().calculateYearDay();
    const day = year.calculateMonthDay();
    const tod = date.getDaySeconds();
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}Z", .{
        year.year, day.month.numeric(), day.day_index + 1, tod.getHoursIntoDay(), tod.getMinutesIntoHour(), tod.getSecondsIntoMinute(), ns % second,
    }) catch unreachable;
}

fn digits(comptime T: type, data: Bytes) !T {
    if (data.len == 0 or std.mem.findNone(u8, data, "0123456789") != null) return error.InvalidTimestamp;
    return std.fmt.parseInt(T, data, 10) catch error.InvalidTimestamp;
}

fn fraction(v: Bytes) !u64 {
    if (v.len > 9) return error.InvalidTimestamp;
    var n = try digits(u64, v);
    for (v.len..9) |_| n *= 10;
    return n;
}

pub fn durationMs(raw: Bytes) !u64 {
    inline for (.{ "ms", "s", "m", "h", "d" }, .{ 1, 1000, 60000, 3600000, 86400000 }) |suffix, factor| {
        if (std.mem.cutSuffix(u8, raw, suffix)) |n| {
            const value = digits(u64, n) catch return error.InvalidDuration;
            return std.math.mul(u64, value, factor) catch error.InvalidDuration;
        }
    }
    return error.InvalidDuration;
}

pub fn parse(raw: Bytes, current: u64) !u64 {
    if (durationMs(raw)) |ms| return current -| (ms *| std.time.ns_per_ms) else |_| {}
    if (std.mem.cutSuffix(u8, raw, "Z")) |date| {
        if (date.len < 19 or date[4] != '-' or date[7] != '-' or date[10] != 'T' or date[13] != ':' or date[16] != ':') return error.InvalidTimestamp;
        const year = try digits(u16, date[0..4]);
        const month = try digits(u8, date[5..7]);
        const day = try digits(u8, date[8..10]);
        const h = try digits(u64, date[11..13]);
        const m = try digits(u64, date[14..16]);
        const s = try digits(u64, date[17..19]);
        if (year < 1970 or year > 2554 or month == 0 or month > 12 or h > 23 or m > 59 or s > 59) return error.InvalidTimestamp;
        if (day == 0 or day > epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return error.InvalidTimestamp;
        var days: u64 = day - 1;
        for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
        for (1..month) |v| days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(v)));
        const sub = if (date.len == 19) 0 else if (date[19] == '.') try fraction(date[20..]) else return error.InvalidTimestamp;
        return combine(days * 86400 + h * 3600 + m * 60 + s, sub);
    }
    if (std.mem.cutScalar(u8, raw, '.')) |pair| return combine(try digits(u64, pair[0]), try fraction(pair[1]));
    return combine(try digits(u64, raw), 0);
}

fn combine(s: u64, sub: u64) !u64 {
    const whole = std.math.mul(u64, s, second) catch return error.InvalidTimestamp;
    return std.math.add(u64, whole, sub) catch error.InvalidTimestamp;
}

test "UTC, Unix timestamps and relative times are interchangeable" {
    const n = try parse("1709164800.456", 0);
    var buf: [30]u8 = undefined;
    try std.testing.expectEqualStrings("2024-02-29T00:00:00.456000000Z", format(&buf, n));
    try std.testing.expectEqual(n, try parse(&buf, 0));
    try std.testing.expectEqual(n - 5 * second, try parse("5s", n));
    try std.testing.expectError(error.InvalidTimestamp, parse("2023-02-29T00:00:00Z", 0));
}
