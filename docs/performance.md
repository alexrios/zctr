# Local performance measurements

> **Historical note:** The `0097659` and `92f2394` sections below measured
> builds using external `crun 1.14.1` and `libarchive 3.7.2`, and the
> `0.2.0-dev`–`0.6.0-dev` parity sections predate `v0.9.x` static bundling
> (`libcrun 1.32`).

These are CLI wall times on one developer workstation. Each sample includes
process creation, the operation, output collection and normal command exit.
The [individual observations](performance.json) include outliers. Use the
results to select work to profile. They are unsuitable as service limits.

## What changed

With 96 saved containers, a full ID now opens the requested definition
directly. A name or prefix still requires a scan, with liveness checks only
for matching candidates. In a separate `strace -f -c` run, a full-ID inspect
went from 497 to 22 openat calls and from 1,673 to 137 total syscalls.

A build verifies each unchanged layer once per invocation. A cached COPY
followed by RUN read 168 full 64 KiB blocks from the blob store instead of 504.
The next build verifies the bytes again. Concurrent publishers retain an
existing valid inode. The extraction of an uncompressed layer now uses the
same read-only file descriptor for hashing and unpacking. Tracing the fixture
import showed zero temporary tar writes, down from 11,048,960 bytes.
Compressed layers still need a seekable temporary tar for whiteout handling.

## Results

Milliseconds on x86_64. Both builds used Zig 0.17.1 ReleaseSafe, native CPU.
Before is commit [0097659](https://github.com/alexrios/zctr/commit/0097659). The source tree hash of the measured revision is
in the JSON. Each column pools three runs. p95 (95th percentile) uses the nearest rank.
Small samples and changes in CPU frequency make the tails particularly noisy.

| Operation | Samples per version | Before median | After median | After p95 |
| --- | ---: | ---: | ---: | ---: |
| Local rootfs | 63 | 6.101 | 5.724 | 23.075 |
| Import and unpack into empty store | 15 | 30.058 | 27.866 | 30.550 |
| Authenticated loopback pull into empty cache | 15 | 17.187 | 16.047 | 36.776 |
| First run after pull, including unpack | 15 | 29.691 | 27.489 | 66.432 |
| Second run after pull | 15 | 12.163 | 11.760 | 25.164 |
| Warm run and remove | 63 | 14.594 | 11.809 | 17.374 |
| Four concurrent runs, entire batch | 63 | 13.778 | 14.854 | 25.747 |
| Exec into a running container | 63 | 3.960 | 3.920 | 4.716 |
| Copy 4 MiB in and back out | 63 | 28.142 | 23.281 | 61.910 |
| Start, log 4 MiB and wait | 63 | 41.744 | 34.117 | 52.936 |
| Replay and receive 4 MiB | 63 | 3.661 | 2.209 | 4.438 |
| Build with cache disabled | 15 | 29.454 | 24.524 | 71.554 |
| Cached build | 63 | 20.971 | 11.065 | 19.502 |
| Inspect by full ID, 96 definitions | 63 | 1.224 | 0.465 | 0.853 |
| Inspect by name | 63 | 2.305 | 0.886 | 1.916 |
| List all 96 | 63 | 2.833 | 1.114 | 3.059 |
| Collection preview | 63 | 0.735 | 0.638 | 0.970 |
| Warm run with 96 definitions | 63 | 13.435 | 12.705 | 19.140 |
| Collection after removing references | 3 | 17.751 | 4.756 | 13.532 |

The four-process batch took 7.8% longer at the median. The log path had no
targeted changes, yet replay time also varied substantially. Only the traced
operations above have direct evidence for the cause of a difference.
Capture including startup reached 117 MiB/s and replay reached 1,811 MiB/s
at the measured medians. The original `c96e563` rootfs command also ran in
each round. Its median was 4.806 ms during the three after rounds.

### Detached memory (commit `92f2394` snapshot)

Historical snapshot recorded at commit `92f2394` (before switching detached
launches to `crun run --detach` and dropping startup text pages; see
[Follow-up on detached supervisor memory](#follow-up-on-detached-supervisor-memory)
below, where `crun` exits after startup and `zctr-watch` drops to `1,210 KiB`
PSS). Median of three snapshots with a sleeping BusyBox, in KiB from
`/proc/PID/smaps_rollup` (or `status` for RSS, Resident Set Size, when restricted). RSS includes
shared mappings; PSS (Proportional Set Size) charges each process a proportional share. These are
snapshots of one container, not incremental or peak costs.

| Process | Network none RSS / PSS | Pasta RSS / PSS |
| --- | ---: | ---: |
| BusyBox | 1500 / 1492 | 1500 / 1492 |
| crun | 3544 / 813 | 3544 / 813 |
| zctr-watch | 3852 / 2021 | 3860 / 2037 |
| pasta.avx2 | absent | 40156 / unavailable |

### Optional rootless comparison

A separate regular user session permitted subordinate ID helpers for all
engines. Each imported the same archive into a new store, warmed it up once
and ran BusyBox true 21 times with networking off and automatic removal.
Each time includes the CLI round trip. Podman used crun, overlay and
cgroupfs. Docker used a disposable rootless daemon, overlay2, cgroupfs and
a private Unix socket. Daemon startup and image import are excluded.

| CLI | Median ms | p95 ms |
| --- | ---: | ---: |
| zctr | 15.439 | 29.921 |
| Podman 4.9.3 | 85.518 | 142.997 |
| Docker 29.8.1 | 94.437 | 111.217 |

The engines have different defaults, service models and bookkeeping.
This single short-lived process does not predict application throughput.

## Reproduce

The host was an Intel Core i9-14900K, 32 logical CPUs, powersave governor,
Linux 7.1.5, ext4, crun 1.14.1, static BusyBox 1.36.1, libarchive 3.7.2,
passt 20240220 and Distribution 2.8.2 (`docker-registry`). Use Python 3.11 or
later. The tar contains BusyBox, an 8 MiB file and 512 small files. Its size
and SHA-256 depend on the BusyBox binary. Cold means empty application
storage. The kernel page cache was left alone. The main series used single-ID
mapping in a session with NoNewPrivs set. Each run gets fresh XDG directories.

```sh
mise run build
taskset --cpu-list 6,8,10,12 python3 tests/benchmark.py zig-out/bin/zctr \
  --samples 21 --containers 96 --registry > run.json
```

Choose CPUs available on the test machine. Remove `--registry` to skip the
local transfer test, which requires `docker-registry` (Distribution v2) and
`htpasswd`. Pass `--baseline /path/to/original/zctr` for the legacy rootfs
measurement.
Build each revision from a separate `git archive` export using
`zig build -Doptimize=ReleaseSafe` and run the same benchmark script against
both binaries. The order was before, after, after, before, before, after.
The six arrays for each operation follow that order.

For a quick local run use `mise run benchmark`. To repeat the optional engine
comparison from a normal user session with rootless tools already installed,
use `taskset --cpu-list 6,8,10,12 mise run compare-rootless`. The comparison
starts and stops its own temporary rootless Docker instance if available.
Neither competing engine is a zctr dependency.

## Follow-up on long-running waiters

With a single 48 KiB environment value in a detached BusyBox sleep, a
`zctr wait` client on `e0fe15e` read the saved definition every 20 ms.
Its RSS rose from 4,092 to 16,372 KiB in five seconds. After switching
to the lifetime lock, RSS stayed at 3,628 KiB across six measurements.
Both runs used native ReleaseSafe. Samples came from smaps_rollup at
0.2 seconds and then once per second. The regression in
[tests/recovery.py](https://github.com/alexrios/zctr/blob/main/tests/recovery.py) bounds reads while waiting and
checks that stopping the workload still reports exit code 137.

## Follow-up on detached supervisor memory

Detached launches use `zctr-watch` as a Linux child subreaper (originally
introduced with `crun run --detach`, now called in-process via statically
linked `libcrun 1.32`) and drop clean executable pages after startup with
`madvise(MADV_DONTNEED)`. The launcher exits once the PID file is published,
leaving one `zctr-watch` supervisor per detached container (`1,210 KiB`
PSS alongside `1,496 KiB` BusyBox PSS with `--network=none` in a fresh
`tests/benchmark.py` sample). In separate sequential Alpine ramps on the
same workstation:

- Across 50 idle containers, total PSS fell from `49.91` to `19.34 MiB`
  (`d6ce832` -> `zctr`; see
  [supervisor comparison](../benchmarks/supervisor/README.md)).
- For a single idle container after dropping startup text pages and skipping
  unnamed scan lookups on `create`, total PSS fell from `2.835` to `1.991 MiB`
  (`34fb36a` -> `new`; see
  [startup and idle memory](../benchmarks/startup/README.md)).

## On-demand Docker API vs Docker 29.8.1

Measured on local Linux 7.1.5 x86_64 (`ReleaseSafe`, `0.2.0-dev` era, 15 warm samples,
`python3 tests/docker_parity_bench.py zig-out/bin/zctr --case 1 --samples 15`,
raw data in [results.json](../benchmarks/case-1-docker-api/results.json))
against the local `dockerd 29.8.1` daemon. Idle `zctr api serve` RSS measured
after warm checks was `2,364 KiB`. The `run --rm` row compares the native
`zctr` CLI directly (with `--pull=never --userns=single`) against `docker run`
using an imported BusyBox image.

| Operation | `zctr` median (ms) | `docker 29.8.1` median (ms) | Ratio |
| --- | ---: | ---: | ---: |
| `GET /_ping` | 0.072 | 0.146 | 2.03× faster |
| `GET /version` | 0.063 | 10.349 | 164.27× faster |
| `docker -H ... version` | 28.015 | 51.857 | 1.85× faster |
| CLI `run --rm --network=none /bin/busybox true` | 40.143 | 180.448 | 4.50× faster |

## BuildKit-style builder vs Docker 29.8.1

Measured with `zctr 0.3.0-dev` on local Linux 7.1.5 x86_64 (`ReleaseSafe`,
`python3 tests/docker_parity_bench.py zig-out/bin/zctr --case 2 --samples 15`,
raw data in [results.json](../benchmarks/case-2-buildkit/results.json)) against
`DOCKER_BUILDKIT=1 docker build` on `Docker 29.8.1`. The recipe uses a
two-stage BusyBox `Dockerfile` with `COPY --link --from=builder` and a `RUN`
step mounting both `--mount=type=cache` and `--mount=type=secret` (cold builds
capped at `min(samples, 7)` rounds).

| Operation | Samples | `zctr` median (ms) | `docker` BuildKit median (ms) | Ratio |
| --- | ---: | ---: | ---: | ---: |
| Cold `--no-cache` build (`cache` + `secret` + `COPY --link`) | 7 | 149.983 | 275.525 | 1.84× faster |
| Warm cached rebuild (`cache` + `secret` + `COPY --link`) | 15 | 39.323 | 191.656 | 4.87× faster |

## Real-world Compose ergonomics vs Docker Compose 5.5.1

Measured with `zctr 0.4.0-dev` on local Linux 7.1.5 x86_64 (`ReleaseSafe`,
`python3 tests/docker_parity_bench.py zig-out/bin/zctr --case 3 --samples 15`,
raw data in [results.json](../benchmarks/case-3-compose/results.json)) against
`docker compose 5.5.1`. The project merges `compose.yaml` + `override.yaml`
with a profiled service, a `configs` file mount, and an environment-backed
`secrets` mount (`up -d` + `down` capped at `min(samples, 7)` rounds).

| Operation | Samples | `zctr` median (ms) | `docker compose` median (ms) | Ratio |
| --- | ---: | ---: | ---: | ---: |
| `compose config -q` (multi-file + profiles + config/secret) | 15 | 0.728 | 34.846 | 47.87× faster |
| `compose up -d` + `compose down` | 7 | 107.796 | 436.671 | 4.05× faster |

## Dual-stack networking and host-gateway vs Docker 29.8.1

Measured with `zctr 0.5.0-dev` on local Linux 7.1.5 x86_64 (`ReleaseSafe`,
`python3 tests/docker_parity_bench.py zig-out/bin/zctr --case 4 --samples 15`,
raw data in [results.json](../benchmarks/case-4-networking/results.json)) against
`Docker 29.8.1` (`run_host_gateway_http` capped at `min(samples, 7)` rounds).
Two separate operations are measured: creating and removing an internal named
network (`zctr` enables dual-stack ULA IPv6 by default), and running BusyBox
`wget` on the default outbound network against a host HTTP listener via
`--add-host host.docker.internal:host-gateway`.

| Operation | Samples | `zctr` median (ms) | `docker` median (ms) | Ratio |
| --- | ---: | ---: | ---: | ---: |
| `network create --internal` + `network rm` | 15 | 3.019 | 137.805 | 45.65× faster |
| `run --rm --add-host host.docker.internal:host-gateway` HTTP | 7 | 74.338 | 248.098 | 3.34× faster |

## `docker` CLI shim vs Docker 29.8.1

Measured with `zctr 0.6.0-dev` on local Linux 7.1.5 x86_64 (`ReleaseSafe`,
`python3 tests/docker_parity_bench.py zig-out/bin/zctr --case 5 --samples 15`,
raw data in [results.json](../benchmarks/case-5-ci-trust/results.json)) via a
`docker` symlink pointing directly to `zctr` (see
[`docker` CLI shim](cli.md#docker-cli-shim)) against native `Docker 29.8.1`.
The workload uses an imported single-binary BusyBox image (`local/bench-shim:v1`)
and a cached `Dockerfile` containing `FROM local/bench-shim:v1` plus
`LABEL bench=shim` (`shim_buildx_build_cached` capped at `min(samples, 7)`
rounds).

| Operation | Samples | `zctr` shim median (ms) | `docker` median (ms) | Ratio |
| --- | ---: | ---: | ---: | ---: |
| `docker version --format '{{json .}}'` | 15 | 0.488 | 13.155 | 26.96× faster |
| `docker run --rm --network=none true` | 15 | 20.689 | 100.783 | 4.87× faster |
| `docker buildx build --load` (cached) | 7 | 5.678 | 73.453 | 12.94× faster |
