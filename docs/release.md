# Release checklist

A passing build covers the tested source and host. Each release candidate
needs its own workload and recovery checks. Keep any unverified features in
the [compatibility matrix](../ROADMAP.md).

## Build and test

Use a disposable checkout, a regular account and the [host prerequisites](install.md).
The offline suite (`mise run test`) requires Python 3.11 or newer, Bash,
`util-linux` `unshare`, a static `busybox`, `pasta` (from `passt`)
with writable `/dev/net/tun` and unprivileged user, mount and network
namespaces (bundled C dependencies are statically compiled into `zctr` via
`build.zig`; see [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)). Installing the `zstd` CLI enables
the zstd layer fixture. Side-by-side external parity checks in `mise run test`
also exercise **Buildah 1.33.7** (`tests/buildah_parity.py`, skipped when
`buildah` is absent or `NoNewPrivs` is active) and **Skopeo 1.13.3**
(`tests/skopeo_parity.py`, using `skopeo` on `PATH` or fetching an
unprivileged package copy when `ZCTR_FETCH_SKOPEO=1` is set). All offline
suites run in disposable XDG directories; live public-registry tests are
separate.

- [ ] Review the default fallback version in `build.zig`, `build.zig.zon`
  dependency hashes, the pinned Zig, GoReleaser, `arbitre` and `shellcheck`
  versions in `mise.toml`, `LICENSE`, `THIRD_PARTY_NOTICES.md`, compatibility
  notes, CLI help and upgrade procedure.
- [ ] Run `mise run check` (which checks Zig formatting, lints GitHub
  Actions workflows + inline shell scripts via [`arbitre`](https://github.com/jdx/arbitre)
  using [`.github/arbitre.yaml`](../.github/arbitre.yaml), and runs `shellcheck`
  on standalone release and Debian maintainer scripts) and
  `mise run test-unit`. Exercise the GitHub Actions workflows locally before
  pushing (`mise run ci:run` sandboxed `ci.yml`, `mise run ci:run:full`
  unsandboxed `ci.yml`, or `mise run ci:run:runtime` unsandboxed `runtime.yml`),
  then check Linux CI on x86_64 and aarch64.
  `.github/workflows/ci.yml` logs `kernel.apparmor_restrict_unprivileged_userns`,
  verifies native `dpkg -i`, conditional `aa-status` load/unload checks (when
  `aa-enabled --quiet` succeeds), a `--network=none --userns=single --rootfs`
  run via `/usr/bin/zctr` and `dpkg --purge` (failing loudly if passwordless
  `sudo` is unavailable on hosted runners; it does not test `apt install`
  dependency resolution or `pasta` under the `.deb` profile). It then enables
  unprivileged user namespaces,
  `/dev/net/tun` and a delegated cgroup v2 subtree (`cpu`, `cpuset`, `io`,
  `memory`, `pids`) on GitHub-hosted `ubuntu-24.04` (`x86_64`) and
  `ubuntu-24.04-arm` (`aarch64`) runners to execute all `26` `zig build test`
  build steps (`38` Zig unit tests, `test.sh`, and `24` Python suites = `63`
  total checks; failing loudly if prerequisites are unavailable on hosted
  runners).
  Inspect skipped steps and record each host limitation.
  The [manual native runtime workflow](https://github.com/alexrios/zctr/actions/workflows/runtime.yml)
  runs a smaller rootfs and OCI suite on Ubuntu 22.04 runners with working
  user namespaces, building a static `musl` binary on each runner.
- [ ] Run `mise run test-runtime` for rootfs and imported image execution
  without pasta. Run `mise run test` for the full offline suite (`26`
  `zig build test` build steps: `38` Zig unit tests, `test.sh`, and `24` Python
  suites = `63` total checks). See [ROADMAP.md](../ROADMAP.md) for per-suite
  coverage including Buildah/Skopeo parity, Engine API, BuildKit, Compose,
  dual-stack IPv6, signing, `docker` shim, rootless `--privileged`, and Go
  templates. Run once in a normal session with `buildah` and `skopeo` (or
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
- [ ] Run optional live nested-runtime gates `mise run test-dind`
  (`zctr`-in-`zctr` and `docker:27-dind`) and `mise run test-kind` (`kind`
  cluster creation, image build/load, Pod/Service HTTP and zero-orphan cleanup).
- [ ] Run `mise run test-distribution` (`tests/oci_distribution.py`, also part
  of `zig build test`) and optionally pass `--distribution-spec DIR` to run
  the upstream `opencontainers/distribution-spec` v1.1 conformance suite
  against the built-in loopback reference registry.
- [ ] Run `mise run test-image` (`tests/oci_image.py`, also part of
  `zig build test`) and optionally pass `--image-spec DIR` (or set
  `OCI_IMAGE_SPEC`) to validate emitted layouts, indexes, manifests, configs
  and descriptors with the upstream `opencontainers/image-spec/schema`
  validators.
- [ ] Run `mise run test-oci` (`tests/oci_conformance.py`, separate from
  `zig build test`) with `opencontainers/runtime-tools` to exercise generated
  `config.json` profiles, `runtimetest`, and the internal `zctr __oci` test
  adapter (not full OCI runtime certification).
- [ ] Inspect test process lifetimes, mount points, volume references and
  cgroup cleanup. Compare [benchmarks](performance.md) on the same host.

## Packaging and publishing (GoReleaser + Homebrew tap)

Releases are built with [GoReleaser](https://goreleaser.com/) using its native
`zig` builder (`.goreleaser.yaml`) and published by
[`.github/workflows/release.yml`](../.github/workflows/release.yml) whenever a
`v*` tag is pushed.

- [ ] Ensure the `GH_PAT` repository secret is configured on `alexrios/zctr`
  with write access (`contents: write`) to `alexrios/homebrew-tap`
  (`.github/workflows/release.yml` maps `GH_PAT` to GoReleaser's
  `HOMEBREW_TAP_GITHUB_TOKEN`):

  ```sh
  gh secret set GH_PAT --repo alexrios/zctr
  ```

- [ ] Run `mise run test-release` and `mise run ci:run:release` locally.
  `mise run test-release` runs `goreleaser check` and
  `goreleaser release --snapshot --clean` (cross-compiling static
  `x86_64-linux-musl` and `aarch64-linux-musl` binaries with `-Dversion`
  injected via `build.zig` options, bundling `LICENSE`, `README.md`,
  `ROADMAP.md`, `THIRD_PARTY_NOTICES.md`, `docs/` and shell completions,
  packaging `amd64` and `arm64` `.deb` files via GoReleaser's `nfpm` packager
  with `/etc/apparmor.d/zctr` and `dh_apparmor`-style maintainer scripts, and
  rendering `dist/homebrew/Casks/zctr.rb`). It then runs `tests/release.sh` to
  verify `checksums.txt`, static ELF headers (`ET_EXEC` non-PIE executable,
  no `PT_INTERP` dynamic linker or `PT_DYNAMIC` table), `.deb` control
  metadata and conffiles (both arches), conditional `apparmor_parser -QT`
  syntax checking (native `.deb` when `apparmor_parser` and
  `/etc/apparmor.d/abi/4.0` exist), and image `import`/`save`/`load` (plain,
  gzip and zstd) plus Compose parsing against the native `.tar.gz` binary.
  `mise run ci:run:release` rehearses
  [`.github/workflows/release.yml`](../.github/workflows/release.yml) inside
  `arbitre run`'s Landlock/seccomp sandbox. On pushed `v*` tags, the workflow
  disables cache restore, stages the tagged release (`mise run release:stage`)
  and runs `tests/release.sh` before publishing.
- [ ] Review the exact commit, `THIRD_PARTY_NOTICES.md`, limitations and
  changelog before tagging. Tag and push to publish the GitHub Release and
  update `Casks/zctr.rb` in `alexrios/homebrew-tap`:

  ```sh
  git tag -a vX.Y.Z -m "Release vX.Y.Z"
  git push origin vX.Y.Z
  ```

- [ ] After `.github/workflows/release.yml` succeeds, verify the published
  release assets and `brew install alexrios/tap/zctr` on a clean Linux host.

For a local reproducibility check across two clean checkouts with independent
Zig caches and different `umask` settings, start at a committed repository
root with mise installed:

```sh
set -euo pipefail
work=$(mktemp -d)
for copy in a b; do
    git clone --quiet . "$work/$copy"
    (
        cd "$work/$copy"
        if [ "$copy" = a ]; then umask 002; else umask 022; fi
        export ZIG_GLOBAL_CACHE_DIR="$PWD/zig-cache"
        mise trust
        mise run test-release
    )
done
cmp "$work/a/dist/checksums.txt" "$work/b/dist/checksums.txt"
for pkg in "$work/a/dist"/zctr_*_linux_*.tar.gz "$work/a/dist"/zctr_*_linux_*.deb; do
    cmp "$pkg" "$work/b/dist/$(basename "$pkg")"
done
printf '%s\n' "$work"
```
