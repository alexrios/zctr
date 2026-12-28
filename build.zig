const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const exe = b.addExecutable(.{
        .name = "zctr",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .link_libc = true,
            .strip = b.option(bool, "strip", "Strip executable debug information"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/unit.zig"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    }) });
    const unit_step = b.step("test-unit", "Run Zig unit tests without container prerequisites");
    unit_step.dependOn(&b.addRunArtifact(unit).step);
    const tests = b.step("test", "Run offline unit and rootless integration tests");
    tests.dependOn(unit_step);
    const smoke = b.addSystemCommand(&.{ "bash", "test.sh" });
    smoke.addArtifactArg(exe);
    tests.dependOn(&smoke.step);
    for ([_][]const u8{ "tests/images.py", "tests/lifecycle.py", "tests/sessions.py", "tests/distribution.py", "tests/transfer.py", "tests/filesystem.py", "tests/operations.py", "tests/networks.py", "tests/build.py", "tests/buildah_parity.py", "tests/skopeo_parity.py", "tests/compose.py", "tests/cli.py", "tests/recovery.py" }) |path| {
        const integration = b.addSystemCommand(&.{ "python3", path });
        integration.addArtifactArg(exe);
        tests.dependOn(&integration.step);
    }

    const alpine = b.addSystemCommand(&.{ "bash", "tests/alpine.sh" });
    alpine.addArtifactArg(exe);
    b.step("test-alpine", "Pull and run Alpine from Docker Hub").dependOn(&alpine.step);
}
