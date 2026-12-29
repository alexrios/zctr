# Roadmap and verification

**Experimental.** Each milestone has an acceptance test and a status.
Verified covers only the checks named. Implemented means code exists
and needs more testing. Blocked identifies a missing prerequisite.
The status and evidence below form the feature compatibility matrix.

| Milestone | Status | Acceptance test | Progress and evidence |
| --- | --- | --- | --- |
| 1. Interactive sessions | Verified | Run and attach to an Alpine PTY, resize it, interrupt an exec, restore the terminal and preserve exit codes. | Real PTYs in tests/sessions.py. Alpine run, exec and attach resized from 24×79 to 52×120, restored termios and returned 39. Ctrl-C left the original PID alive. |
| 2. Runtime options | Verified | Check image, file and CLI precedence, argv boundaries, working directory, hostname, identities and writable mount exceptions. | Verified environment files, explicit overrides, arguments, hostname, read-only mode, tmpfs and cwd. tests/cli.py verified image defaults, global config, environment files and CLI overrides in order. |
| 3. Networking | Verified | Exercise pasta, DNS, outbound IP, none and host modes, multiple TCP/UDP loopback forwards, collisions and cleanup. | tests/network.py verifies loopback TCP/UDP, dynamic ports, duplicate rejection, helper cleanup and namespace modes. Alpine resolved DNS. curl in nginx:alpine returned HTTP 200 over both IPv4 and IPv6 from a fresh namespace. No host sysctl change. |
| 4. Storage | Verified | Mount read-only and writable paths, initialize volumes, reuse data, protect referenced volumes and bind sources. | tests/images.py verified copy-up, bind contents, read-only mounts, anonymous cleanup and protection after stop. tests/workloads.py confirmed PostgreSQL writes after removal and recreation. |
| 5. Lifecycle | Verified | Recreate runtime state from persistent definitions, retain stopped changes and reconcile stale or concurrent operations. | tests/images.py and tests/sessions.py cover retained writes, GC, runtime directory loss, rename, wait across auto-removal, concurrent starts and exclusion across two runtime directories. tests/recovery.py terminated the supervisor, checked helper exit and lease retention, discarded the runtime directory and recovered a saved file after restart. No physical reboot. |
| 6. Identities | Verified | Verify single and subordinate mappings, named users, groups, keep-id, ownership, hard links and extended attributes with six image families. | Verified all six images with a short command. Tested subordinate maps, named nobody and wheel group, keep-id and restored GID 42 with a regular user session. nginx served HTTP, Redis returned a saved value and PostgreSQL retained a SQL row. Fresh extraction tests include UTF-8 pax link targets. |
| 7. Resources | Verified | Read back effective cgroup v2 limits, test ulimits, inspect processes, accounting and OOM outcomes. | Verified memory.max 268435456, cpu.max 50000 100000, pids.max 128, nofile 1024, CPU weight, swap, accounting, whole-group freeze and an OOM exit of 137. With `Delegate=cpu cpuset io memory pids` on host `user@.service`, `tests/operations.py` and `tests/workloads.py` verified live `cpuset.cpus` and `cpuset.mems` canonicalization, `cpuset.*.effective` readback, `sched_getaffinity(2)` pinning, and explicit exit 125 rejection for out-of-topology IDs (`InvalidCgroupValue`), parent-excluded CPUs (`CpuSetNotEffective`) and undelegated subtrees (`CpuSetControllerNotDelegated`). |
| 8. Isolation | Verified | Check capabilities, no-new-privileges, seccomp, system paths, archive containment, private metadata and failure cleanup. | Internal security audit completed: verified zero-capability single-ID execution, Seccomp 2 (including blocked `unshare` on run and exec), NoNewPrivs 1, masked `/proc/kcore`/`/proc/keys`/`/proc/latency_stats`/`/sys/devices/virtual/powercap`, read-only `/proc/sys` and `/proc/irq`, descriptor closure on both run and exec, tar hardlink/symlink/`..`/trailing-slash/UTF-8 pax containment, `0o700`/`0o600` cache and runtime metadata permissions, world-writable cache rejection and failed-start cleanup in tests/recovery.py and tests/images.py. No independent external security audit. |
| 9. Distribution | Verified | Round-trip OCI and Docker archives, select platforms, tag, inspect, transfer and deduplicate against a disposable authenticated registry. | Real loopback registry, synthetic login, repeated push with zero new blobs and cold pull passed. Verified helper protocol, six bearer grants, 196608 resumed bytes and foreign arm64 selection. Skopeo 1.13.3 read the OCI directory and both tar formats (Docker tar archives carry a single image; multi-platform OCI layouts and registry transfers are covered in Milestone 20). |
| 10. Operations | Verified | Check health and backoff, explicit stop semantics, history, system reporting, cleanup and opt-in user units. | tests/operations.py verified health transitions, grace period, timeout cleanup, retries at 100 and 200 ms, stop during backoff, event rotation, reports, conservative prune, systemd-analyze verification and live `systemctl --user` runtime link/start/restart/stop/`unless-stopped` skip with clean teardown. No physical reboot test. |
| 11. Logs | Verified | Verify stream metadata, filters, retention, concurrent followers, lost records and compatibility under rotation. | tests/lifecycle.py verified line tails, time bounds, stderr selection, JSON, binary encoding, disabled capture, rotation, legacy replay, multiple readers and skipped-byte reports. |
| 12. Filesystems | Verified | Copy both ways, inspect changes and mounts, commit an image and compare immutable source trees. | tests/filesystem.py covers live and stopped cp, mount expiry and exclusion, read-only views, immutable base data, opaque directories, deletions, hard links, xattrs, deterministic commit and flat export. Also verified Alpine with single and subordinate mappings. |
| 13. Named networks | Verified | Test membership, aliases, service discovery, separation, connect, disconnect and collection. | tests/networks.py verified isolated DNS and routing, 128 KiB HTTP transfers, multiple memberships, live attach and detach, eight concurrent reservations, rename, restart and prune. Two Alpine containers exchanged UDP by alias. Dual-stack ULA IPv6 and `host-gateway` are verified in Milestone 24. |
| 14. Builds | Verified | Build a multi-stage context, run the image, reproduce the metadata and check cache hits, invalidation and pruning. | tests/build.py served HTTP from a scratch build, reused 18/18 steps, checked changed inputs, target selection, concurrent builds and pruning. A separate Alpine-to-nginx build served HTTP 200, passed its health check, reused 8/8 steps and produced the same digest without cache. See the [syntax subset](docs/build.md). |
| 15. Compose | Verified | Start an app with PostgreSQL and Redis, check discovery, health ordering, persistence, project ownership and teardown. | [Supported subset](docs/compose.md). tests/compose.py covers validation, project isolation, rollback, orphans, foreground interruption and concurrent up. tests/compose_workloads.py served HTTP 200 with three healthy services. PostgreSQL and Redis counters advanced together from 1 to 4 through restart, stop/start and recreation. |
| 16. CLI | Verified | Check discoverability, configuration, filtering, structured output, errors and shell completions. | tests/cli.py covered the command index, grouped aliases, JSON errors, restricted configuration, redaction, list filters and order. Bash and Fish returned command suggestions. A Zsh 5.9 PTY completed compose down. See the [CLI reference](docs/cli.md). |
| 17. Performance | Verified | Measure cold and warm operations, concurrency, memory, logging, builds and collection on an identified machine. | [Six measured runs and raw data](docs/performance.md) on x86_64. Full-ID inspect took 0.465 ms and a cached build took 11.065 ms at the median. The four-process batch was 7.8% slower. Tested local rootless Podman and Docker separately. |
| 18. Release | Verified | Run regression and acceptance suites, reproduce release builds, distinguish native from cross-target checks and document installation and recovery. | See [release evidence](#release-evidence), [installation and upgrade](docs/install.md), [recovery](docs/troubleshooting.md) and the [release checklist](docs/release.md). |

## Release evidence

This section records the Milestone 18 verification snapshot for commit
[92f2394](https://github.com/alexrios/zctr/commit/92f2394), tested on
2026-12-28. The local host used an unprivileged account on Linux 7.1.5
x86_64, ext4, Zig 0.17.1 and crun 1.14.1. At `92f2394`, the full test and Alpine build completed 20/20 steps with
15/15 Zig tests; Milestones 19–24 add `tests/buildah_parity.py`,
`tests/skopeo_parity.py`, `tests/api.py`, `tests/buildkit.py`,
`tests/compose_ergonomics.py`, and `tests/host_gateway.py` (22 Zig unit tests
across 50 `zig build test` steps). The extracted
x86_64 ReleaseSafe binary also passed the offline suite, Alpine, the
loopback registry and the service tests in isolated XDG directories.

Two builds from separate directories with independent compiler caches
produced byte-identical tarballs for both targets. A clean install under a
temporary home ran Alpine 3.25.1. Those historical `92f2394` packages targeted
glibc 2.36 and external crun 1.14.1, and no binary release was uploaded.
Current `HEAD` builds static `musl` binaries bundling `libcrun 1.32` (plus
`libarchive`, `libyaml`, `zlib`, `zstd`, `json-c`, `libcap` and `libseccomp`)
and publishes via GoReleaser and `alexrios/homebrew-tap`.

| Environment | Verified coverage | Limits |
| --- | --- | --- |
| Local x86_64 | Interactive, network, database, resource (including live `cpuset` on current `HEAD`), build, Compose and recovery scenarios A through G below. | No physical reboot (`cpuset` was undelegated at `92f2394` and verified live on current `HEAD`). |
| [GitHub Ubuntu 24.04, x86_64 and ARM64](https://github.com/alexrios/zctr/actions/runs/52224825331) | Both native packages ran version, archive round trips and Compose parsing. Both machines passed the Zig tests. | User namespace mapping was denied. The container step was skipped on these runners. |
| [GitHub Ubuntu 22.04, x86_64 and ARM64](https://github.com/alexrios/zctr/actions/runs/52224841822) | Native source builds ran rootless BusyBox with crun 0.17, a local rootfs and imported OCI images. Archive round trips and failed-load recovery passed. | The full network, cgroup and database suites ran on local x86_64 only. |

- **A**. An Alpine 3.25.1 PTY resized from 24×79 to 52×120, returned 39
  and restored terminal settings.
- **B**. nginx 1.31.11 served HTTP, logged the request, reported its version
  through exec and shut down cleanly. Separate IPv4 and IPv6 requests both
  returned HTTP 200. Port tests used dynamic loopback addresses.
- **C**. A PostgreSQL 17 row survived restart and recreation with the same
  named volume. Both connections accepted SQL after startup.
- **D**. Kernel files reported 256 MiB memory, 128 MiB swap, a half-CPU
  quota, weight 39 and 128 processes. A separate memory-bound workload
  reported an OOM kill. At `92f2394` the missing `cpuset` controller produced exit 125; on current `HEAD` with `Delegate=cpu cpuset io memory pids`, live CPU and memory-node affinity (`cpuset.cpus`, `cpuset.mems`, `sched_getaffinity`) and out-of-range/non-effective rejection passed.
- **E**. The Alpine-to-nginx multi-stage build served HTTP 200 and passed
  its health check. Rebuilding reused 8/8 steps and kept the image digest.
- **F**. The application, PostgreSQL and Redis were healthy. Four HTTP 200
  responses showed both counters progressing together from 1 to 4 through
  restart, stop/start and recreation. Teardown released volumes and networks.
- **G**. The suite checked immutable layers, retained leases, concurrent
  metadata, interrupted transfers, log rotation, runtime and supervisor
  loss, empty cgroup recovery and cleanup. A separate upgrade from
  [c96e563](https://github.com/alexrios/zctr/commit/c96e563) reused an Alpine
  layer with the same inode and ctime, read the old log, stopped the
  running container and removed it.

## Buildah and Skopeo parity

Milestones 19 and 20 extend the initial 1–18 baseline to cover scripted
image construction, multi-platform manifest lists, cross-transport copying
and repository signing against pinned reference versions of
[Buildah](https://github.com/containers/buildah) (1.33.7) and
[Skopeo](https://github.com/containers/skopeo) (1.13.3), building on
distribution, filesystems and builds (milestones 9, 12 and 14).

| Milestone | Status | Acceptance test | Progress and evidence |
| --- | --- | --- | --- |
| 19. Buildah image builds | Verified | Build from scratch and from a base image, both with a Containerfile and through scripted working-container operations. Mount, copy files, run commands, configure metadata, commit and publish OCI and Docker images. Compare files, ownership, configuration and runtime behavior with Buildah. Verify multi-platform manifests and cleanup after failure. | Pinned against **Buildah 1.33.7** in [docs/build.md](docs/build.md) and `tests/buildah_parity.py`. Verified `from` (`scratch` and base image), writable `mount`/`umount`, `builder copy`/`add` (globs, `--chown`, `--chmod`, `--from`), `builder run`, `builder config` (set/unset), `commit` (`--format oci\|docker`, `--squash`, `--rm`), `build --format docker`, side-by-side file/ownership (`1001:1002`)/config/runtime parity with Buildah 1.33.7, `manifest create/add/remove/inspect/push` (`amd64`+`arm64` OCI index and Docker manifest list, read back by Buildah), GC preservation and failure cleanup. |
| 20. Skopeo image operations | Verified | Inspect remote manifests and list tags without downloading layers. Copy and sync multi-platform images between disposable registries, OCI layouts and archives. Compare results with Skopeo, verify digest preservation and format conversion, test signing and trust-policy rejection, and confirm remote deletion affects only the selected image. | Pinned against **Skopeo 1.13.3** in [docs/images.md](docs/images.md) and `tests/skopeo_parity.py`. Verified zero-layer remote `image inspect` (`--remote`, `--raw`, `--config`, `--platform`) and RFC 5988 paginated `list-tags` with zero layer GETs; stateless single- and multi-platform `copy` and `sync` across `docker://`, `oci:`, `oci-archive:`, `docker-archive:`, `dir:` and `containers-storage:`; `--preserve-digests` and `--format oci\|docker` conversion; ECDSA P-256 sigstore `keygen`/`sign`/`verify` and `containers-policy.json` enforcement (`reject`, `insecureAcceptAnything`, `sigstoreSigned` + `signedIdentity`) before layer downloads; selective remote `image delete` (`--tag-only` and digest); failure cleanup; and side-by-side tag, manifest, sync and bidirectional signature verification against Skopeo 1.13.3. |

## Ecosystem extensions

Milestones 21+ extend the 1–20 baseline for day-to-day development and CI
workflows (Engine API, BuildKit-style builds, Compose ergonomics, dual-stack
networking, keyless signing, and CI compatibility).

| Milestone | Status | Acceptance test | Progress and evidence |
| --- | --- | --- | --- |
| 21. Docker-compatible Engine API | Verified | Serve an opt-in, on-demand Docker Engine HTTP/1.1 Unix socket API with `SO_PEERCRED` UID enforcement, systemd socket activation, idle timeout, labels, `create --rm`, build, exec, multiplexed logs, archive copy and volume/network CRUD. | Documented in [docs/api.md](docs/api.md) and tested in `tests/api.py` (19/19 unit tests, 47/47 `zig build test` steps) on local Linux 7.1.5 x86_64 and a secondary Linux 7.0.0 x86_64 host. Real `docker 29.8.1` CLI verified `version` (`1.47`) and `info` (`Driver: overlayfs`) against `zctr api serve`. Medians in [results.json](benchmarks/case-1-docker-api/results.json) (15 samples, see [docs/performance.md](docs/performance.md#on-demand-docker-api-vs-docker-2981)): `/_ping` `0.072` ms vs `0.146` ms (`dockerd`), `/version` `0.063` ms vs `10.349` ms (`dockerd`), `docker -H ... version` `28.015` ms vs `51.857` ms (`dockerd`), CLI `run --rm --network=none /bin/busybox true` `40.143` ms vs `180.448` ms (`docker`), `zctr api serve` RSS `2,364 KiB`. |
| 22. BuildKit-style builder | Verified | Support `RUN --mount=type=cache\|secret\|ssh\|tmpfs\|bind`, `RUN --network=none\|default\|host`, `--secret`, `--ssh`, rebaseable `COPY --link`/`ADD --link`, registry cache (`--cache-from`/`--cache-to mode=min\|max`), and `builder du`/`prune` for persistent `build-mounts`. | Documented in [docs/build.md](docs/build.md) and tested in `tests/buildkit.py` (20/20 unit tests, 48/48 `zig build test` steps) on local Linux 7.1.5 x86_64 and a secondary Linux 7.0.0 x86_64 host. Verified secret non-leak and rotation invalidation (with zero-overwrite cleanup in `src/buildroot.zig`), SSH agent socket forwarding, `COPY --link --from=builder` rebase cache hit across base changes, context `bind` traversal rejection (`125`) and `rw` non-mutation, `bind from=stage` file/dir, pushed cache entry counts (`mode=max > mode=min > 0`) and cold `CACHED (registry)` restores. Medians in [results.json](benchmarks/case-2-buildkit/results.json) (see [docs/performance.md](docs/performance.md#buildkit-style-builder-vs-docker-2981)): cold `--no-cache` build `149.983` ms vs `275.525` ms (`1.84×`), warm cached rebuild `39.323` ms vs `191.656` ms (`4.87×`) vs `Docker 29.8.1` BuildKit. |
| 23. Real-world Compose ergonomics | Verified | Support repeatable `-f`/`--env-file`/`--profile` (`COMPOSE_FILE`, `COMPOSE_PROFILES`, `compose.override.yaml`), multi-file deep merge, `include`, `extends`, `profiles`, `configs`/`secrets` with rotation recreate, object `env_file`, `${VAR:?msg}`, `labels`/`expose`/`init`/`platform`/`shm_size`, CLI `--shm-size`, and `compose watch`. | Documented in [docs/compose.md](docs/compose.md) and tested in `tests/compose_ergonomics.py` (21/21 unit tests, 49/49 `zig build test` steps) on local Linux 7.1.5 x86_64 and a secondary Linux 7.0.0 x86_64 host. Verified `${VAR:?msg}` custom diagnostic, secret redaction/non-leak, external-secret and circular-`extends` rejection, profile filtering, config rotation recreate, `develop.watch` `sync` via `inotify` (`--once`), and `--shm-size 16m`. Medians in [results.json](benchmarks/case-3-compose/results.json) (see [docs/performance.md](docs/performance.md#real-world-compose-ergonomics-vs-docker-compose-551)): `compose config -q` `0.728` ms vs `34.846` ms (`47.87×`), `compose up -d` + `down` `107.796` ms vs `436.671` ms (`4.05×`) vs `docker compose 5.5.1`. |
| 24. Dual-stack IPv4/IPv6 networks and host gateway | Verified | Support ULA IPv6 `fd7a:6374:7200:<prefix>::/64` on named networks (`--ipv6[=true\|false]`, Compose `enable_ipv6`), `65536`-byte IPv4/IPv6 TUN switching, DNS `AAAA` and RFC 4074 `NODATA`, plus `--add-host`, `--host-gateway`, and Compose `extra_hosts` while preserving `--no-map-gw` by default. | Documented in [docs/networks.md](docs/networks.md) and tested in `tests/networks.py` and `tests/host_gateway.py` (22/22 unit tests, 50/50 `zig build test` steps) on local Linux 7.1.5 x86_64 and a secondary Linux 7.0.0 x86_64 host. Verified live IPv6 HTTP transfer, `AAAA` DNS lookup, `NODATA` on `--ipv6=false`, `--add-host` / `--host-gateway` / Compose `extra_hosts` reaching host HTTP listener, and default `--no-map-gw` isolation. Medians in [results.json](benchmarks/case-4-networking/results.json) (see [docs/performance.md](docs/performance.md#dual-stack-networking-and-host-gateway-vs-docker-2981)): `network create`+`rm` `3.019` ms vs `137.805` ms (`45.65×`), `run --rm --add-host ...:host-gateway` HTTP `74.338` ms vs `248.098` ms (`3.34×`) vs `Docker 29.8.1`. |
