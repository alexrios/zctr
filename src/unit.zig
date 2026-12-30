test {
    _ = @import("help.zig");
    _ = @import("listing.zig");
    _ = @import("yaml.zig");
    _ = @import("interpolate.zig");
    _ = @import("registry.zig");
    _ = @import("time.zig");
    _ = @import("policy.zig");
    _ = @import("dns.zig");
    _ = @import("context.zig");
    _ = @import("buildconfig.zig");
    _ = @import("cgroups.zig");
    _ = @import("trust.zig");
    _ = @import("trust_x509.zig");
    _ = @import("docker_shim.zig");
    _ = @import("health.zig");
    _ = @import("api_http.zig");
    _ = @import("buildmounts.zig");
    _ = @import("composemerge.zig");
    _ = @import("options.zig");
    _ = @import("layer.zig");
    _ = @import("image.zig");
    _ = @import("network.zig");
    _ = @import("networks.zig");
    _ = @import("template.zig");
    const pack = @import("pack.zig");
    try @import("std").testing.expectEqual(@as(u64, 4 * 1024 * 1024 * 1024), pack.max_bytes);
}
