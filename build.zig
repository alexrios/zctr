const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .abi = .musl,
        },
    });
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip executable debug information");
    const version = b.option([]const u8, "version", "Release version string") orelse "0.1.0-dev";
    const linkage: ?std.builtin.LinkMode = b.option(std.builtin.LinkMode, "linkage", "Executable link mode") orelse
        if (target.result.abi.isMusl()) .static else null;

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);

    const c_deps = addBundledCLibs(b, target, optimize);

    const exe = b.addExecutable(.{
        .name = "zctr",
        .linkage = linkage,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .link_libc = true,
            .strip = strip,
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addOptions("build_options", build_options);
    exe.root_module.linkLibrary(c_deps);
    b.installArtifact(exe);

    const completions_step = b.step("completions", "Generate bash, zsh and fish shell completions");
    const wf = b.addWriteFiles();
    const gen_src = wf.add("gen_completions.zig",
        \\const std = @import("std");
        \\const help = @import("help");
        \\pub fn main(init: std.process.Init) !u8 {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    return help.completion(init, args[1..]);
        \\}
        \\
    );
    const help_mod = b.createModule(.{
        .root_source_file = b.path("src/help.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const host_exe = b.addExecutable(.{
        .name = "zctr-completions",
        .root_module = b.createModule(.{
            .root_source_file = gen_src,
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{.{ .name = "help", .module = help_mod }},
        }),
    });
    for ([_][2][]const u8{
        .{ "bash", "zctr.bash" },
        .{ "zsh", "_zctr" },
        .{ "fish", "zctr.fish" },
    }) |pair| {
        const gen = b.addRunArtifact(host_exe);
        gen.addArg(pair[0]);
        const out = gen.captureStdOut(.{});
        completions_step.dependOn(&b.addInstallFileWithDir(out, .{ .custom = "completions" }, pair[1]).step);
    }

    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/unit.zig"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    }) });
    unit.linkage = linkage;
    unit.root_module.addOptions("build_options", build_options);
    unit.root_module.linkLibrary(c_deps);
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

fn addBundledCLibs(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const zlib_dep = b.dependency("zlib", .{});
    const zstd_dep = b.dependency("zstd", .{});
    const libyaml_dep = b.dependency("libyaml", .{});
    const libarchive_dep = b.dependency("libarchive", .{});

    const config_h = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "config.h",
    }, .{
        .LIBARCHIVE_VERSION_STRING = "3.8.12",
        .LIBARCHIVE_VERSION_NUMBER = 3008012,
        .HAVE_DECL_INT32_MAX = 1,
        .HAVE_DECL_INT32_MIN = 1,
        .HAVE_DECL_INT64_MAX = 1,
        .HAVE_DECL_INT64_MIN = 1,
        .HAVE_DECL_INTMAX_MAX = 1,
        .HAVE_DECL_INTMAX_MIN = 1,
        .HAVE_DECL_SIZE_MAX = 1,
        .HAVE_DECL_SSIZE_MAX = 1,
        .HAVE_DECL_UINT32_MAX = 1,
        .HAVE_DECL_UINT64_MAX = 1,
        .HAVE_DECL_UINTMAX_MAX = 1,
        .HAVE_DIRENT_H = 1,
        .HAVE_EILSEQ = 1,
        .HAVE_ERRNO_H = 1,
        .HAVE_FCHMOD = 1,
        .HAVE_FCHOWN = 1,
        .HAVE_FCNTL = 1,
        .HAVE_FCNTL_H = 1,
        .HAVE_FORK = 1,
        .HAVE_FSEEKO = 1,
        .HAVE_FUTIMENS = 1,
        .HAVE_GETEGID = 1,
        .HAVE_GETEUID = 1,
        .HAVE_GETPID = 1,
        .HAVE_GETRANDOM = 1,
        .HAVE_GMTIME_R = 1,
        .HAVE_ICONV = 1,
        .HAVE_ICONV_H = 1,
        .HAVE_INTTYPES_H = 1,
        .HAVE_LANGINFO_H = 1,
        .HAVE_LIBZ = 1,
        .HAVE_LIBZSTD = 1,
        .HAVE_LIMITS_H = 1,
        .HAVE_LINUX_FS_H = 1,
        .HAVE_LOCALE_H = 1,
        .HAVE_LOCALTIME_R = 1,
        .HAVE_LSTAT = 1,
        .HAVE_MBRTOWC = 1,
        .HAVE_MKSTEMP = 1,
        .HAVE_NL_LANGINFO = 1,
        .HAVE_PIPE = 1,
        .HAVE_POLL = 1,
        .HAVE_POLL_H = 1,
        .HAVE_POSIX_SPAWNP = 1,
        .HAVE_PTHREAD_H = 1,
        .HAVE_READLINK = 1,
        .HAVE_SELECT = 1,
        .HAVE_SETLOCALE = 1,
        .HAVE_SIGNAL_H = 1,
        .HAVE_SPAWN_H = 1,
        .HAVE_STAT = 1,
        .HAVE_STDARG_H = 1,
        .HAVE_STDINT_H = 1,
        .HAVE_STDLIB_H = 1,
        .HAVE_STRERROR_R = 1,
        .HAVE_STRINGS_H = 1,
        .HAVE_STRING_H = 1,
        .HAVE_STRUCT_STAT_ST_MTIM_TV_NSEC = 1,
        .HAVE_SYMLINK = 1,
        .HAVE_SYS_POLL_H = 1,
        .HAVE_SYS_RANDOM_H = 1,
        .HAVE_SYS_SELECT_H = 1,
        .HAVE_SYS_STAT_H = 1,
        .HAVE_SYS_SYSMACROS_H = 1,
        .HAVE_SYS_TIME_H = 1,
        .HAVE_SYS_TYPES_H = 1,
        .HAVE_SYS_WAIT_H = 1,
        .HAVE_TIMEGM = 1,
        .HAVE_TIME_H = 1,
        .HAVE_UNISTD_H = 1,
        .HAVE_UTIMENSAT = 1,
        .HAVE_VFORK = 1,
        .HAVE_WAITPID = 1,
        .HAVE_WCHAR_H = 1,
        .HAVE_WCRTOMB = 1,
        .HAVE_WCSLEN = 1,
        .HAVE_WCTOMB = 1,
        .HAVE_WMEMCMP = 1,
        .HAVE_WMEMCPY = 1,
        .HAVE_WMEMMOVE = 1,
        .HAVE_ZLIB_H = 1,
        .HAVE_ZSTD_H = 1,
        .MAJOR_IN_SYSMACROS = 1,
    });

    const mod = b.createModule(.{
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    mod.addConfigHeader(config_h);
    mod.addIncludePath(zlib_dep.path("."));
    mod.addIncludePath(zstd_dep.path("lib"));
    mod.addIncludePath(zstd_dep.path("lib/common"));
    mod.addIncludePath(libyaml_dep.path("include"));
    mod.addIncludePath(libyaml_dep.path("src"));
    mod.addIncludePath(libarchive_dep.path("libarchive"));

    const common_cflags: []const []const u8 = &.{
        "-std=gnu11",
        "-D_GNU_SOURCE",
        "-ffunction-sections",
        "-fdata-sections",
        "-fno-sanitize=undefined",
    };

    mod.addCSourceFiles(.{
        .root = zlib_dep.path("."),
        .files = &.{
            "adler32.c",
            "crc32.c",
            "inffast.c",
            "inflate.c",
            "inftrees.c",
            "zutil.c",
        },
        .flags = common_cflags,
    });

    mod.addCSourceFiles(.{
        .root = zstd_dep.path("lib"),
        .files = &.{
            "common/debug.c",
            "common/entropy_common.c",
            "common/error_private.c",
            "common/fse_decompress.c",
            "common/xxhash.c",
            "common/zstd_common.c",
            "decompress/huf_decompress.c",
            "decompress/zstd_ddict.c",
            "decompress/zstd_decompress.c",
            "decompress/zstd_decompress_block.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-D_GNU_SOURCE",
            "-DZSTD_DISABLE_ASM=1",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });

    const libyaml_cflags: []const []const u8 = &.{
        "-std=gnu11",
        "-D_GNU_SOURCE",
        "-DYAML_DECLARE_STATIC=1",
        "-DYAML_VERSION_MAJOR=0",
        "-DYAML_VERSION_MINOR=2",
        "-DYAML_VERSION_PATCH=7",
        "-DYAML_VERSION_STRING=\"0.2.7\"",
        "-ffunction-sections",
        "-fdata-sections",
        "-fno-sanitize=undefined",
    };
    mod.addCSourceFiles(.{
        .root = libyaml_dep.path("src"),
        .files = &.{
            "api.c",
            "parser.c",
            "reader.c",
            "scanner.c",
        },
        .flags = libyaml_cflags,
    });

    const archive_shims = b.addWriteFiles();
    // Verify src/yaml.zig extern struct sizes and offsets against bundled yaml.h on every target.
    _ = archive_shims.add("yaml_abi_assert.c",
        \\#include <stddef.h>
        \\#include <yaml.h>
        \\_Static_assert(sizeof(yaml_parser_t) == 480, "yaml_parser_t size mismatch");
        \\_Static_assert(offsetof(yaml_parser_t, error) == 0, "yaml_parser_t.error offset");
        \\_Static_assert(offsetof(yaml_parser_t, problem) == 8, "yaml_parser_t.problem offset");
        \\_Static_assert(offsetof(yaml_parser_t, problem_offset) == 16, "yaml_parser_t.problem_offset");
        \\_Static_assert(offsetof(yaml_parser_t, problem_value) == 24, "yaml_parser_t.problem_value");
        \\_Static_assert(offsetof(yaml_parser_t, problem_mark) == 32, "yaml_parser_t.problem_mark offset");
        \\_Static_assert(sizeof(yaml_event_t) == 104, "yaml_event_t size mismatch");
        \\_Static_assert(offsetof(yaml_event_t, start_mark) == 56, "yaml_event_t.start_mark offset");
        \\_Static_assert(offsetof(yaml_event_t, end_mark) == 80, "yaml_event_t.end_mark offset");
        \\_Static_assert(offsetof(yaml_event_t, data.scalar.anchor) == 8, "scalar.anchor offset");
        \\_Static_assert(offsetof(yaml_event_t, data.scalar.tag) == 16, "scalar.tag offset");
        \\_Static_assert(offsetof(yaml_event_t, data.scalar.value) == 24, "scalar.value offset");
        \\_Static_assert(offsetof(yaml_event_t, data.scalar.length) == 32, "scalar.length offset");
        \\_Static_assert(offsetof(yaml_event_t, data.scalar.plain_implicit) == 40, "scalar.plain_implicit offset");
        \\_Static_assert(offsetof(yaml_event_t, data.scalar.quoted_implicit) == 44, "scalar.quoted_implicit offset");
        \\_Static_assert(offsetof(yaml_event_t, data.scalar.style) == 48, "scalar.style offset");
        \\
    );
    mod.addCSourceFiles(.{
        .root = archive_shims.getDirectory(),
        .files = &.{"yaml_abi_assert.c"},
        .flags = libyaml_cflags,
    });
    _ = archive_shims.add("archive_write_filetype_unsupported.c",
        \\#include "archive_platform.h"
        \\#include <errno.h>
        \\#include "archive.h"
        \\#include "archive_private.h"
        \\#include "archive_entry.h"
        \\#include "archive_write_set_format_private.h"
        \\void __archive_write_entry_filetype_unsupported(
        \\    struct archive *a, struct archive_entry *entry, const char *format) {
        \\    archive_set_error(a, ARCHIVE_ERRNO_FILE_FORMAT,
        \\        "%s: %s format cannot archive files with mode 0%lo",
        \\        archive_entry_pathname(entry), format,
        \\        (unsigned long)archive_entry_mode(entry));
        \\}
        \\
    );
    // Reject ambiguous REGTYPE tar entries carrying non-zero payload under a trailing-slash path.
    _ = archive_shims.add("archive_read_support_format_tar_strict.c",
        \\#include "archive_platform.h"
        \\#include "archive.h"
        \\#include "archive_entry.h"
        \\#include "archive_private.h"
        \\#define archive_entry_sparse_clear(e) do { \
        \\    if (archive_entry_size(e) > 0) { \
        \\        archive_set_error(&a->archive, ARCHIVE_ERRNO_MISC, \
        \\            "Directory entry cannot have non-zero size"); \
        \\        return ARCHIVE_FATAL; \
        \\    } \
        \\    (archive_entry_sparse_clear)(e); \
        \\} while (0)
        \\#include "archive_read_support_format_tar.c"
        \\
    );
    const libarchive_cflags: []const []const u8 = &.{
        "-std=gnu11",
        "-D_GNU_SOURCE",
        "-DHAVE_CONFIG_H=1",
        "-DLIBARCHIVE_STATIC=1",
        "-DICONV_CONST=",
        "-ffunction-sections",
        "-fdata-sections",
        "-fno-sanitize=undefined",
    };
    mod.addCSourceFiles(.{
        .root = archive_shims.getDirectory(),
        .files = &.{
            "archive_write_filetype_unsupported.c",
            "archive_read_support_format_tar_strict.c",
        },
        .flags = libarchive_cflags,
    });

    mod.addCSourceFiles(.{
        .root = libarchive_dep.path("libarchive"),
        .files = &.{
            "archive_acl.c",
            "archive_check_magic.c",
            "archive_cmdline.c",
            "archive_crc32.c",
            "archive_entry.c",
            "archive_entry_copy_stat.c",
            "archive_entry_link_resolver.c",
            "archive_entry_sparse.c",
            "archive_entry_stat.c",
            "archive_entry_strmode.c",
            "archive_entry_xattr.c",
            "archive_options.c",
            "archive_pack_dev.c",
            "archive_parse_date.c",
            "archive_random.c",
            "archive_read.c",
            "archive_read_append_filter.c",
            "archive_read_open_fd.c",
            "archive_read_set_options.c",
            "archive_read_support_filter_gzip.c",
            "archive_read_support_filter_none.c",
            "archive_read_support_filter_program.c",
            "archive_read_support_filter_zstd.c",
            "archive_string.c",
            "archive_string_sprintf.c",
            "archive_time.c",
            "archive_util.c",
            "archive_virtual.c",
            "archive_write.c",
            "archive_write_add_filter_none.c",
            "archive_write_open_fd.c",
            "archive_write_set_format_pax.c",
            "archive_write_set_format_ustar.c",
            "archive_write_set_options.c",
            "filter_fork_posix.c",
        },
        .flags = libarchive_cflags,
    });

    return b.addLibrary(.{
        .linkage = .static,
        .name = "zctr_c",
        .root_module = mod,
    });
}
