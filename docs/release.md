# Release checklist

A passing build covers the tested source and host. Each release candidate
needs its own workload and recovery checks. Keep any unverified features in
the [compatibility matrix](../ROADMAP.md).

## Build and test

Use a disposable checkout, a regular account and the [host prerequisites](install.md).
The offline suite (`mise run test`) requires Python 3.11 or newer, Bash,
`util-linux` `unshare`, a static `busybox`, `crun`, `pasta` (from `passt`)
with writable `/dev/net/tun`, `libarchive.so.13`, `libyaml-0.so.2` and
unprivileged user, mount and network namespaces. Installing `zstd` enables
the zstd layer fixture. Side-by-side external parity checks in `mise run test`
also exercise **Buildah 1.33.7** (`tests/buildah_parity.py`, skipped when
`buildah` is absent or `NoNewPrivs` is active) and **Skopeo 1.13.3**
(`tests/skopeo_parity.py`, using `skopeo` on `PATH` or fetching an
unprivileged package copy when `ZCTR_FETCH_SKOPEO=1` is set). All offline
suites run in disposable XDG directories; live public-registry tests are
separate.

- [ ] Review the version in `src/system.zig`, the pinned Zig version, license,
  compatibility notes, CLI help and upgrade procedure.
- [ ] Run `mise run check` and `mise run test-unit`. Check Linux CI on x86_64
  and aarch64. Inspect skipped steps and record each host limitation.
  The [manual native runtime workflow](https://github.com/alexrios/zctr/actions/workflows/runtime.yml)
  runs a smaller rootfs and OCI suite on Ubuntu 22.04 runners with working
  user namespaces. It builds against the runner's C library.
- [ ] Run `mise run test-runtime` for rootfs and imported image execution
  without pasta. Run `mise run test` for the full 20-step offline suite,
  covering concurrency, log rotation, interrupted transfers, runtime-loss
  restart, Buildah working-container and multi-platform `manifest` workflows
  (`tests/buildah_parity.py`) and Skopeo remote inspection, cross-transport
  `copy`/`sync`, ECDSA P-256 sigstore `keygen`/`sign`/`verify`, `policy.json`
  enforcement and selective `image delete` (`tests/skopeo_parity.py`). Run
  once in a normal session with `buildah` and `skopeo` (or
  `ZCTR_FETCH_SKOPEO=1`) so live reference-tool comparisons are not skipped,
  and verify clean teardown even on failure.
- [ ] Run `mise run test-alpine` for public pulls, rootless networking and
  immutable layers. Try `zctr run --rm -it alpine sh` in an actual terminal.
  Resize, interrupt a command and exit. Verify that the terminal is restored.
- [ ] Run `mise run test-upgrade -- /path/to/original/zctr` with a trusted
  build of commit `c96e563`. It pulls Alpine into disposable storage and
  checks old logs, live container management and reuse of an existing layer.
- [ ] Run `mise run test-workloads` from a session with subordinate mappings
  and delegated cgroup v2. Check nginx HTTP, database persistence, resource
  counters, OOM status and the effective CPU set where available.
- [ ] Run `mise run test-compose` for the three-service application. Check
  DNS, health ordering, persistent counters and cleanup. Verify the native
  multi-stage HTTP build and cache reuse in the offline build test.
- [ ] Run `mise run test-registry` with `docker-registry` (Distribution v2)
  and `htpasswd` on `PATH`. It pulls Alpine and pushes only to a disposable
  loopback registry. Check retry, authentication, reuse of existing blobs
  and logout.
- [ ] Inspect test process lifetimes, mount points, volume references and
  cgroup cleanup. Compare [benchmarks](performance.md) on the same host.

## Packaging

- [ ] Run `mise run release` to build `zctr-linux-x86_64.tar.gz`,
  `zctr-linux-aarch64.tar.gz` and `SHA256SUMS` under `zig-out/release`, and
  `mise run test-release` to run the native package smoke test on each
  available architecture (covering image `import`, `save`, `load` and Compose
  parsing). Track container execution separately from package checks.
- [ ] Export the same revision twice into empty directories, use independent
  Zig caches and compare both tarballs byte for byte. The build script fixes
  the CPU baseline, glibc target, archive ordering, timestamps and ownership.
- [ ] Check `sha256sum --check SHA256SUMS` inside each output directory.
  Verify that the tarballs contain the executable, license and documentation.
  `SHA256SUMS` verifies archive integrity only; publisher authenticity
  requires an external signature distributed out-of-band. Review a fresh
  install and an upgrade using disposable data.
- [ ] Review the exact revision, checksums, limitations and source availability
  before distribution. Packaging and CI leave the binaries local to the build.

For a reproducibility check, start at the repository root with mise installed.
This example retains the two exports for inspection.

```sh
set -euo pipefail
work=$(mktemp -d)
for copy in a b; do
    mkdir "$work/$copy"
    git archive HEAD | tar -x -C "$work/$copy"
    (
        cd "$work/$copy"
        export ZIG_GLOBAL_CACHE_DIR="$PWD/zig-cache"
        mise trust
        mise run test-release
    )
done
for file in SHA256SUMS zctr-linux-x86_64.tar.gz zctr-linux-aarch64.tar.gz; do
    cmp "$work/a/zig-out/release/$file" "$work/b/zig-out/release/$file"
done
printf '%s\n' "$work"
```
