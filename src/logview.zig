const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Index = @import("logindex.zig");
const time = @import("time.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const Bytes = []const u8;
const View = @This();

target: ?Bytes = null,
follow: bool = false,
json: bool = false,
timestamps: bool = false,
tail: ?u64 = null,
since: ?u64 = null,
until: ?u64 = null,
stream: ?Index.Stream = null,

pub fn parse(io: Io, args: []const Bytes) !View {
    var result = View{};
    var i: usize = 0;
    const now = time.now(io);
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "--follow") or eq(arg, "-f")) {
            result.follow = true;
        } else if (eq(arg, "--timestamps") or eq(arg, "-t")) {
            result.timestamps = true;
        } else if (eq(arg, "--json")) {
            result.json = true;
        } else if (try Options.value(args, &i, "--tail") orelse try Options.value(args, &i, "-n")) |v| {
            result.tail = if (eq(v, "all")) null else std.fmt.parseInt(u64, v, 10) catch return error.InvalidTail;
        } else if (try Options.value(args, &i, "--since")) |v| {
            result.since = try time.parse(v, now);
        } else if (try Options.value(args, &i, "--until")) |v| {
            result.until = try time.parse(v, now);
        } else if (try Options.value(args, &i, "--stream")) |v| {
            result.stream = std.meta.stringToEnum(Index.Stream, v) orelse return error.InvalidLogStream;
        } else if (result.target == null and !mem.startsWith(u8, arg, "-")) {
            result.target = arg;
        } else return error.Usage;
    }
    if (result.target == null) return error.Usage;
    return result;
}

pub fn structured(self: View) bool {
    return self.json or self.timestamps or self.since != null or self.until != null or self.stream != null;
}

pub fn include(self: View, rec: Index.Record) bool {
    if (self.stream) |stream| if (stream != rec.stream) return false;
    if (self.since) |t| if ((rec.timestamp orelse return false) < t) return false;
    if (self.until) |t| if ((rec.timestamp orelse return false) >= t) return false;
    return true;
}

pub fn render(self: View, io: Io, data: Bytes, rec: Index.Record) !void {
    if (!self.include(rec)) return;
    if (!self.json and !self.timestamps) return Io.File.stdout().writeStreamingAll(io, data);
    var buf: [16384]u8 = undefined;
    var writer = Io.File.stdout().writerStreaming(io, &buf);
    const out = &writer.interface;
    var stamp: [30]u8 = undefined;
    const date = if (rec.timestamp) |t| time.format(&stamp, t) else null;
    var remaining = data;
    while (remaining.len != 0) {
        const n = if (mem.findScalar(u8, remaining, '\n')) |k| k + 1 else remaining.len;
        const line = remaining[0..n];
        remaining = remaining[n..];
        if (self.json) {
            const valid = std.unicode.utf8ValidateSlice(line);
            var encoded: [std.base64.standard.Encoder.calcSize(32768)]u8 = undefined;
            try std.json.Stringify.value(.{
                .time = date,
                .stream = rec.stream,
                .log = if (valid) line else std.base64.standard.Encoder.encode(&encoded, line),
                .encoding = if (valid) @as(Bytes, "utf-8") else "base64",
                .partial = line[n - 1] != '\n',
            }, .{}, out);
            try out.writeByte('\n');
        } else {
            try out.print("{s} {s}", .{ date orelse "unknown", line });
        }
    }
    try out.flush();
}
