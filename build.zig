const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .abi = .musl,
        },
    });
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip executable debug information");
    const version = b.option([]const u8, "version", "Release version string") orelse "0.11.0-dev";
    const linkage: ?std.builtin.LinkMode = b.option(std.builtin.LinkMode, "linkage", "Executable link mode") orelse
        if (target.result.abi.isMusl()) .static else null;

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    build_options.addOption([]const u8, "crun_version", "1.32");

    const c_deps = addBundledCLibs(b, target, optimize);
    const libcrun = addLibcrun(b, target, optimize);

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
    exe.root_module.linkLibrary(libcrun);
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
    unit.root_module.linkLibrary(libcrun);
    const unit_step = b.step("test-unit", "Run Zig unit tests without container prerequisites");
    unit_step.dependOn(&b.addRunArtifact(unit).step);
    const tests = b.step("test", "Run offline unit and rootless integration tests");
    tests.dependOn(unit_step);
    const smoke = b.addSystemCommand(&.{ "bash", "test.sh" });
    smoke.addArtifactArg(exe);
    tests.dependOn(&smoke.step);
    for ([_][]const u8{ "tests/images.py", "tests/lifecycle.py", "tests/sessions.py", "tests/distribution.py", "tests/transfer.py", "tests/oci_distribution.py", "tests/oci_image.py", "tests/filesystem.py", "tests/operations.py", "tests/networks.py", "tests/host_gateway.py", "tests/privileged.py", "tests/docker_compat.py", "tests/caveats_proof.py", "tests/build.py", "tests/buildkit.py", "tests/buildah_parity.py", "tests/skopeo_parity.py", "tests/trust_ci.py", "tests/compose.py", "tests/compose_ergonomics.py", "tests/cli.py", "tests/recovery.py", "tests/api.py" }) |path| {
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

fn addLibcrun(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const crun_dep = b.dependency("crun", .{});
    const json_c_dep = b.dependency("json_c", .{});
    const libcap_dep = b.dependency("libcap", .{});
    const libseccomp_dep = b.dependency("libseccomp", .{});

    // 1. json-c (MIT)
    const jsonc_config = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "config.h",
    }, .{
        .HAVE_ATOMIC_BUILTINS = 1,
        .HAVE_DECL_INFINITY = 1,
        .HAVE_DECL_ISINF = 1,
        .HAVE_DECL_ISNAN = 1,
        .HAVE_DECL_NAN = 1,
        .HAVE_DUPLOCALE = 1,
        .HAVE_ENDIAN_H = 1,
        .HAVE_FCNTL_H = 1,
        .HAVE_GETRANDOM = 1,
        .HAVE_INTTYPES_H = 1,
        .HAVE_LIMITS_H = 1,
        .HAVE_LOCALE_H = 1,
        .HAVE_OPEN = 1,
        .HAVE_REALLOC = 1,
        .HAVE_SETLOCALE = 1,
        .HAVE_SNPRINTF = 1,
        .HAVE_STDARG_H = 1,
        .HAVE_STDINT_H = 1,
        .HAVE_STRDUP = 1,
        .HAVE_STRINGS_H = 1,
        .HAVE_STRNCASECMP = 1,
        .HAVE_SYSLOG_H = 1,
        .HAVE_SYS_PARAM_H = 1,
        .HAVE_SYS_RANDOM_H = 1,
        .HAVE_SYS_STAT_H = 1,
        .HAVE_SYS_TYPES_H = 1,
        .HAVE_UNISTD_H = 1,
        .HAVE_USELOCALE = 1,
        .HAVE_VASPRINTF = 1,
        .HAVE_VSYSLOG = 1,
        .HAVE___THREAD = 1,
        .STDC_HEADERS = 1,
        .VERSION = "0.19",
    });
    const jsonc_public_config = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "json_config.h",
    }, .{
        .JSON_C_HAVE_INTTYPES_H = 1,
    });
    const jsonc_mod = b.createModule(.{
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    jsonc_mod.addConfigHeader(jsonc_config);
    jsonc_mod.addConfigHeader(jsonc_public_config);
    jsonc_mod.addIncludePath(json_c_dep.path("."));
    // json-c headers are included as <json-c/json.h> by libocispec and libcrun.
    const jsonc_inc_src = wf_copy_jsonc_headers(b, json_c_dep);
    jsonc_mod.addIncludePath(jsonc_inc_src.path(b, "json-c"));
    jsonc_mod.addCSourceFiles(.{
        .root = json_c_dep.path("."),
        .files = &.{
            "arraylist.c",
            "debug.c",
            "json_c_version.c",
            "json_object.c",
            "json_object_iterator.c",
            "json_patch.c",
            "json_pointer.c",
            "json_tokener.c",
            "json_util.c",
            "json_visit.c",
            "libjson.c",
            "linkhash.c",
            "printbuf.c",
            "random_seed.c",
            "strerror_override.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-D_GNU_SOURCE",
            "-DSPEC___THREAD=__thread",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });
    const jsonc_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zctr_jsonc",
        .root_module = jsonc_mod,
    });

    // 2. libcap (BSD-3-Clause)
    const cap_names_h = genCapNamesHeader(b, libcap_dep);
    const libcap_mod = b.createModule(.{
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    libcap_mod.addIncludePath(libcap_dep.path("libcap"));
    libcap_mod.addIncludePath(libcap_dep.path("libcap/include"));
    libcap_mod.addIncludePath(cap_names_h.dirname());
    libcap_mod.addCSourceFiles(.{
        .root = libcap_dep.path("libcap"),
        .files = &.{
            "cap_alloc.c",
            "cap_extint.c",
            "cap_file.c",
            "cap_flag.c",
            "cap_proc.c",
            "cap_syscalls.c",
            "cap_text.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-D_GNU_SOURCE",
            "-D_LIBPSX_PTHREAD_LINKAGE",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });
    const libcap_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zctr_libcap",
        .root_module = libcap_mod,
    });

    // 3. libseccomp (LGPL-2.1)
    const seccomp_config = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "configure.h",
    }, .{
        .HAVE_DLFCN_H = 1,
        .HAVE_INTTYPES_H = 1,
        .HAVE_LINUX_SECCOMP_H = 1,
        .HAVE_STDINT_H = 1,
        .HAVE_STDIO_H = 1,
        .HAVE_STDLIB_H = 1,
        .HAVE_STRINGS_H = 1,
        .HAVE_STRING_H = 1,
        .HAVE_SYS_STAT_H = 1,
        .HAVE_SYS_TYPES_H = 1,
        .HAVE_UNISTD_H = 1,
        .STDC_HEADERS = 1,
        .PACKAGE = "libseccomp",
        .PACKAGE_NAME = "libseccomp",
        .PACKAGE_VERSION = "2.6.2",
        .VERSION = "2.6.2",
    });
    const seccomp_h = b.addConfigHeader(.{
        .style = .{ .autoconf_at = libseccomp_dep.path("include/seccomp.h.in") },
        .include_path = "seccomp.h",
    }, .{
        .VERSION_MAJOR = 2,
        .VERSION_MINOR = 6,
        .VERSION_MICRO = 2,
    });
    const seccomp_mod = b.createModule(.{
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    seccomp_mod.addConfigHeader(seccomp_config);
    seccomp_mod.addConfigHeader(seccomp_h);
    seccomp_mod.addIncludePath(libseccomp_dep.path("."));
    seccomp_mod.addIncludePath(libseccomp_dep.path("include"));
    seccomp_mod.addIncludePath(libseccomp_dep.path("src"));
    seccomp_mod.addCSourceFiles(.{
        .root = libseccomp_dep.path("src"),
        .files = &.{
            "api.c",
            "system.c",
            "helper.c",
            "gen_pfc.c",
            "gen_bpf.c",
            "hash.c",
            "db.c",
            "arch.c",
            "arch-x86.c",
            "arch-x86_64.c",
            "arch-x32.c",
            "arch-arm.c",
            "arch-aarch64.c",
            "arch-loongarch64.c",
            "arch-m68k.c",
            "arch-mips.c",
            "arch-mips64.c",
            "arch-mips64n32.c",
            "arch-parisc.c",
            "arch-parisc64.c",
            "arch-ppc.c",
            "arch-ppc64.c",
            "arch-riscv64.c",
            "arch-s390.c",
            "arch-s390x.c",
            "arch-sh.c",
            "syscalls.c",
            "syscalls.perf.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-D_GNU_SOURCE",
            "-DHAVE_CONFIG_H=1",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });
    const seccomp_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zctr_libseccomp",
        .root_module = seccomp_mod,
    });

    // 4. libocispec (Apache-2.0, bundled inside crun tarball)
    const ocispec_config = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "config.h",
    }, .{
        .HAVE_DLFCN_H = 1,
        .HAVE_INTTYPES_H = 1,
        .HAVE_STDINT_H = 1,
        .HAVE_STDIO_H = 1,
        .HAVE_STDLIB_H = 1,
        .HAVE_STRINGS_H = 1,
        .HAVE_STRING_H = 1,
        .HAVE_SYS_STAT_H = 1,
        .HAVE_SYS_TYPES_H = 1,
        .HAVE_UNISTD_H = 1,
        .HAVE_WCHAR_H = 1,
        .STDC_HEADERS = 1,
        .PACKAGE = "libocispec",
        .PACKAGE_VERSION = "0.1",
    });
    const ocispec_mod = b.createModule(.{
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    ocispec_mod.addConfigHeader(ocispec_config);
    ocispec_mod.addIncludePath(crun_dep.path("libocispec/src"));
    ocispec_mod.addIncludePath(jsonc_inc_src);
    ocispec_mod.addConfigHeader(jsonc_public_config);
    ocispec_mod.addCSourceFiles(.{
        .root = crun_dep.path("libocispec"),
        .files = &.{
            "src/ocispec/json_common.c",
            "src/ocispec/runtime_spec_schema_config_freebsd.c",
            "src/ocispec/runtime_spec_schema_config_linux.c",
            "src/ocispec/runtime_spec_schema_config_schema.c",
            "src/ocispec/runtime_spec_schema_config_solaris.c",
            "src/ocispec/runtime_spec_schema_config_vm.c",
            "src/ocispec/runtime_spec_schema_config_windows.c",
            "src/ocispec/runtime_spec_schema_config_zos.c",
            "src/ocispec/runtime_spec_schema_defs.c",
            "src/ocispec/runtime_spec_schema_defs_freebsd.c",
            "src/ocispec/runtime_spec_schema_defs_linux.c",
            "src/ocispec/runtime_spec_schema_defs_vm.c",
            "src/ocispec/runtime_spec_schema_defs_windows.c",
            "src/ocispec/runtime_spec_schema_defs_zos.c",
            "src/ocispec/runtime_spec_schema_features_linux.c",
            "src/ocispec/runtime_spec_schema_features_schema.c",
            "src/ocispec/runtime_spec_schema_state_schema.c",
            "src/ocispec/image_spec_schema_config_schema.c",
            "src/ocispec/image_spec_schema_content_descriptor.c",
            "src/ocispec/image_spec_schema_defs.c",
            "src/ocispec/image_spec_schema_defs_descriptor.c",
            "src/ocispec/image_spec_schema_image_index_schema.c",
            "src/ocispec/image_spec_schema_image_layout_schema.c",
            "src/ocispec/image_spec_schema_image_manifest_schema.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-D_GNU_SOURCE",
            "-DHAVE_CONFIG_H=1",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });
    const ocispec_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zctr_libocispec",
        .root_module = ocispec_mod,
    });

    // 5. libcrun (LGPL-2.1+)
    const crun_config = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "config.h",
    }, .{
        .HAVE_ATOMIC_INT = 1,
        .HAVE_CAP = 1,
        .HAVE_COPY_FILE_RANGE = 1,
        .HAVE_DLFCN_H = 1,
        .HAVE_EACCESS = 1,
        .HAVE_FGETXATTR = 1,
        .HAVE_FSCONFIG_CMD_CREATE_LINUX_MOUNT_H = 1,
        .HAVE_HSEARCH_R = 1,
        .HAVE_INTTYPES_H = 1,
        .HAVE_LINUX_IOPRIO_H = 1,
        .HAVE_LINUX_OPENAT2_H = 1,
        .HAVE_LOG2 = 1,
        .HAVE_MEMFD_CREATE = 1,
        .HAVE_SECCOMP = 1,
        .HAVE_SECCOMP_EXPORT_BPF_MEM = 1,
        .HAVE_SECCOMP_GET_NOTIF_SIZES = 1,
        .HAVE_SECCOMP_H = 1,
        .HAVE_STATX = 1,
        .HAVE_STDATOMIC_H = 1,
        .HAVE_STDINT_H = 1,
        .HAVE_STDIO_H = 1,
        .HAVE_STDLIB_H = 1,
        .HAVE_STRINGS_H = 1,
        .HAVE_STRING_H = 1,
        .HAVE_SYS_CAPABILITY_H = 1,
        .HAVE_SYS_STAT_H = 1,
        .HAVE_SYS_TYPES_H = 1,
        .HAVE_UNISTD_H = 1,
        .PACKAGE = "crun",
        .PACKAGE_NAME = "crun",
        .PACKAGE_STRING = "crun 1.32",
        .PACKAGE_VERSION = "1.32",
        .SECCOMP_ARCH_RESOLVE_NAME = 1,
        .STDC_HEADERS = 1,
        .VERSION = "1.32",
    });
    const crun_mod = b.createModule(.{
        .link_libc = true,
        .target = target,
        .optimize = optimize,
    });
    crun_mod.addConfigHeader(crun_config);
    crun_mod.addConfigHeader(seccomp_h);
    crun_mod.addConfigHeader(jsonc_public_config);
    const crun_shims = b.addWriteFiles();
    // libcrun includes <argp.h> (which transitively brings in <ctype.h> on glibc); musl does not ship argp.h.
    _ = crun_shims.add("argp.h", "#include <ctype.h>\n");
    _ = crun_shims.add("git-version.h", "#define GIT_VERSION \"1.32\"\n");
    // libcrun's ELF constructor calls ensure_cloned_binary() on every startup,
    // copying the whole binary into a memfd and breaking /proc/self/exe for
    // non-container commands (e.g. `generate systemd` and `zctr-watch`).
    // Rename the real implementation so src/crun.zig calls it only for __runtime
    // and __exec, keeping CVE-2019-5736 protection where containers execute.
    _ = crun_shims.add("cloned_binary_wrap.c",
        \\int zctr_libcrun_ensure_cloned_binary(void);
        \\int ensure_cloned_binary(void) { return 0; }
        \\#define ensure_cloned_binary zctr_libcrun_ensure_cloned_binary
        \\#include "cloned_binary.c"
        \\
    );
    crun_mod.addIncludePath(crun_shims.getDirectory());
    crun_mod.addIncludePath(crun_dep.path("src"));
    crun_mod.addIncludePath(crun_dep.path("src/libcrun"));
    crun_mod.addIncludePath(crun_dep.path("libocispec/src"));
    crun_mod.addIncludePath(libcap_dep.path("libcap/include"));
    crun_mod.addIncludePath(libseccomp_dep.path("include"));
    crun_mod.addIncludePath(jsonc_inc_src);
    crun_mod.addCSourceFiles(.{
        .root = crun_dep.path("."),
        .files = &.{
            "src/libcrun/utils.c",
            "src/libcrun/string_map.c",
            "src/libcrun/ring_buffer.c",
            "src/libcrun/cgroup-cgroupfs.c",
            "src/libcrun/cgroup-resources.c",
            "src/libcrun/cgroup-setup.c",
            "src/libcrun/cgroup-systemd.c",
            "src/libcrun/cgroup-utils.c",
            "src/libcrun/cgroup.c",
            "src/libcrun/chroot_realpath.c",
            "src/libcrun/container.c",
            "src/libcrun/criu.c",
            "src/libcrun/custom-handler.c",
            "src/libcrun/ebpf.c",
            "src/libcrun/error.c",
            "src/libcrun/handlers/handler-utils.c",
            "src/libcrun/handlers/krun.c",
            "src/libcrun/handlers/mono.c",
            "src/libcrun/handlers/spin.c",
            "src/libcrun/handlers/wasmedge.c",
            "src/libcrun/handlers/wasmer.c",
            "src/libcrun/handlers/wasmtime.c",
            "src/libcrun/handlers/wamr.c",
            "src/libcrun/intelrdt.c",
            "src/libcrun/io_priority.c",
            "src/libcrun/linux.c",
            "src/libcrun/mount_flags.c",
            "src/libcrun/scheduler.c",
            "src/libcrun/mempolicy.c",
            "src/libcrun/seccomp.c",
            "src/libcrun/seccomp_notify.c",
            "src/libcrun/signals.c",
            "src/libcrun/spec.c",
            "src/libcrun/status.c",
            "src/libcrun/net_device.c",
            "src/libcrun/terminal.c",
            "src/libcrun/blake3/blake3.c",
            "src/libcrun/blake3/blake3_portable.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-DLIBCRUN_PUBLIC=",
            "-DCRUN_LIBDIR=\"/nonexistent\"",
            "-DBLAKE3_NO_SSE2=1",
            "-DBLAKE3_NO_SSE41=1",
            "-DBLAKE3_NO_AVX2=1",
            "-DBLAKE3_NO_AVX512=1",
            "-DBLAKE3_USE_NEON=0",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });
    crun_mod.addCSourceFiles(.{
        .root = crun_shims.getDirectory(),
        .files = &.{"cloned_binary_wrap.c"},
        .flags = &.{
            "-std=gnu11",
            "-DLIBCRUN_PUBLIC=",
            "-DCRUN_LIBDIR=\"/nonexistent\"",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });
    crun_mod.linkLibrary(ocispec_lib);
    crun_mod.linkLibrary(jsonc_lib);
    crun_mod.linkLibrary(libcap_lib);
    crun_mod.linkLibrary(seccomp_lib);
    return b.addLibrary(.{
        .linkage = .static,
        .name = "zctr_libcrun",
        .root_module = crun_mod,
    });
}

fn wf_copy_jsonc_headers(
    b: *std.Build,
    json_c_dep: *std.Build.Dependency,
) std.Build.LazyPath {
    const wf = b.addWriteFiles();
    const names = [_][]const u8{
        "arraylist.h",
        "debug.h",
        "json_c_version.h",
        "json_inttypes.h",
        "json_object.h",
        "json_object_iterator.h",
        "json_patch.h",
        "json_pointer.h",
        "json_tokener.h",
        "json_types.h",
        "json_util.h",
        "json_visit.h",
        "linkhash.h",
        "printbuf.h",
    };
    for (names) |name| {
        _ = wf.addCopyFile(json_c_dep.path(name), b.fmt("json-c/{s}", .{name}));
    }
    _ = wf.add("json-c/json.h",
        \\#ifndef _json_h_
        \\#define _json_h_
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\#include "arraylist.h"
        \\#include "debug.h"
        \\#include "json_c_version.h"
        \\#include "json_object.h"
        \\#include "json_object_iterator.h"
        \\#include "json_patch.h"
        \\#include "json_pointer.h"
        \\#include "json_tokener.h"
        \\#include "json_util.h"
        \\#include "linkhash.h"
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\#endif
        \\
    );
    return wf.getDirectory();
}

fn genCapNamesHeader(
    b: *std.Build,
    libcap_dep: *std.Build.Dependency,
) std.Build.LazyPath {
    const wf = b.addWriteFiles();
    const src = wf.add("gen_cap_names.zig",
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const arena = init.arena.allocator();
        \\    const io = init.io;
        \\    const args = try init.minimal.args.toSlice(arena);
        \\    const input = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1024 * 1024));
        \\    var names: [256]?[]const u8 = @splat(null);
        \\    var max_cap: usize = 0;
        \\    var max_len: usize = 0;
        \\    var lines = std.mem.splitScalar(u8, input, '\n');
        \\    while (lines.next()) |line| {
        \\        const trimmed = std.mem.trim(u8, line, " \t\r");
        \\        if (!std.mem.startsWith(u8, trimmed, "#define")) continue;
        \\        var tok = std.mem.tokenizeAny(u8, trimmed["#define".len..], " \t");
        \\        const macro = tok.next() orelse continue;
        \\        const val_str = tok.next() orelse continue;
        \\        if (tok.next() != null) continue;
        \\        if (!std.mem.startsWith(u8, macro, "CAP_")) continue;
        \\        const idx = std.fmt.parseInt(usize, val_str, 10) catch continue;
        \\        if (idx >= names.len) continue;
        \\        const lower = try arena.dupe(u8, macro);
        \\        for (lower) |*c| c.* = std.ascii.toLower(c.*);
        \\        names[idx] = lower;
        \\        if (idx + 1 > max_cap) max_cap = idx + 1;
        \\        if (lower.len > max_len) max_len = lower.len;
        \\    }
        \\    var out = std.Io.Writer.Allocating.init(arena);
        \\    const w = &out.writer;
        \\    try w.print("#define __CAP_BITS       {d}\n", .{max_cap});
        \\    try w.print("#define __CAP_NAME_SIZE  {d}\n\n", .{max_len + 1});
        \\    try w.writeAll("#ifdef LIBCAP_PLEASE_INCLUDE_ARRAY\n#define LIBCAP_CAP_NAMES { \\\n");
        \\    for (0..max_cap) |i| {
        \\        if (names[i]) |n| {
        \\            try w.print("      /* {d} */\t\"{s}\", \\\n", .{ i, n });
        \\        } else {
        \\            try w.print("      /* {d} */\tNULL, \\\n", .{i});
        \\        }
        \\    }
        \\    try w.writeAll("  }\n#endif /* LIBCAP_PLEASE_INCLUDE_ARRAY */\n");
        \\    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = out.written() });
        \\}
        \\
    );
    const gen_exe = b.addExecutable(.{
        .name = "gen-cap-names",
        .root_module = b.createModule(.{
            .root_source_file = src,
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run = b.addRunArtifact(gen_exe);
    run.addFileArg(libcap_dep.path("libcap/include/uapi/linux/capability.h"));
    return run.addOutputFileArg("cap_names.h");
}
