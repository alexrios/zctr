# Roadmap and verification

**Experimental.** Each milestone has an acceptance test and a status.
Verified covers only the checks named. Implemented means code exists
and needs more testing. Blocked identifies a missing prerequisite.

| Milestone | Status | Acceptance test | Progress and evidence |
| --- | --- | --- | --- |
| 1. Interactive sessions | Verified | Run and attach to an Alpine PTY, resize it, interrupt an exec, restore the terminal and preserve exit codes. | Real PTYs in tests/sessions.py. Alpine run, exec and attach resized from 24×79 to 52×120, restored termios and returned 39. Ctrl-C left the original PID alive. |
| 2. Runtime options | In progress | Check image, file and CLI precedence, argv boundaries, working directory, hostname, identities and writable mount exceptions. | Verified environment files, explicit overrides, arguments, hostname, read-only mode, tmpfs and cwd. Global configuration pending. |
| 3. Networking | Verified | Exercise pasta, DNS, outbound IP, none and host modes, multiple TCP/UDP loopback forwards, collisions and cleanup. | tests/network.py verifies loopback TCP/UDP, dynamic ports, duplicate rejection, helper cleanup and namespace modes. Alpine resolved DNS. curl in nginx:alpine returned HTTP 200 over both IPv4 and IPv6 from a fresh namespace. No host sysctl change. |
| 4. Storage | Verified | Mount read-only and writable paths, initialize volumes, reuse data, protect referenced volumes and bind sources. | tests/images.py verified copy-up, bind contents, read-only mounts, anonymous cleanup and protection after stop. tests/workloads.py confirmed PostgreSQL writes after removal and recreation. |
| 5. Lifecycle | In progress | Recreate runtime state from persistent definitions, retain stopped changes and reconcile stale or concurrent operations. | tests/images.py and tests/sessions.py cover retained writes, GC, runtime directory loss, rename, wait across auto-removal, concurrent starts and exclusion across two runtime directories. Verified cgroup freeze and thaw. Host reboot simulated by discarding the runtime directory. |
| 6. Identities | Verified | Verify single and subordinate mappings, named users, groups, keep-id, ownership, hard links and extended attributes with six image families. | Verified all six images with a short command. Tested subordinate maps, named nobody and wheel group, keep-id and restored GID 42 with a regular user session. nginx served HTTP, Redis returned a saved value and PostgreSQL retained a SQL row. Fresh extraction tests include UTF-8 pax link targets. |
| 7. Resources | In progress | Read back effective cgroup v2 limits, test ulimits, inspect processes, accounting and OOM outcomes. | Verified memory.max 268435456, cpu.max 50000 100000, pids.max 128, nofile 1024, CPU weight, swap, accounting, whole-group freeze and an OOM exit of 137. Blocked on cpuset delegation. A requested unavailable controller returns an error. |
| 8. Isolation | In progress | Check capabilities, no-new-privileges, seccomp, system paths, archive containment, private metadata and failure cleanup. | Verified zero-capability single-ID execution, Seccomp 2, NoNewPrivs 1, hard links, user attributes and protected extraction. Added private records, restricted mount destinations and descriptor closure on exec. Further review pending. |
| 9. Distribution | Verified | Round-trip OCI and Docker archives, select platforms, tag, inspect, transfer and deduplicate against a disposable authenticated registry. | Real loopback registry, synthetic login, repeated push with zero new blobs and cold pull passed. Verified helper protocol, six bearer grants, 196608 resumed bytes and foreign arm64 selection. Skopeo 1.13.3 read the OCI directory and both tar formats. Single-image archives only. |
| 10. Operations | Pending | Check health and backoff, explicit stop semantics, history, system reporting, cleanup and opt-in user units. | Health, restart and operational commands |
| 11. Logs | Verified | Verify stream metadata, filters, retention, concurrent followers, lost records and compatibility under rotation. | tests/lifecycle.py verified line tails, time bounds, stderr selection, JSON, binary encoding, disabled capture, rotation, legacy replay, multiple readers and skipped-byte reports. |
| 12. Filesystems | Pending | Copy both ways, inspect changes and mounts, commit an image and compare immutable source trees. | Filesystem utilities |
| 13. Named networks | Pending | Test membership, aliases, service discovery, separation, connect, disconnect and collection. | Named networks |
| 14. Builds | Pending | Build a multi-stage context, run the image, reproduce the metadata and check cache hits, invalidation and pruning. | Builder |
| 15. Compose | Pending | Start an app with PostgreSQL and Redis, check discovery, health ordering, persistence, project ownership and teardown. | Compose subset |
| 16. CLI | Pending | Check discoverability, configuration, filtering, structured output, errors and shell completions. | CLI consistency |
| 17. Performance | Pending | Measure cold and warm operations, concurrency, memory, logging, builds and collection on an identified machine. | Performance measurements |
| 18. Release | In progress | Run regression and acceptance suites, reproduce release builds, distinguish native from cross-target checks and document installation and recovery. | Native baseline verified. Packaging, CI and additional checks pending. |

The implementation starts with persistence and process ownership because
restart, attach, network cleanup and filesystem utilities share those contracts.
Builds follow verified image import and snapshotting. Compose follows single
service orchestration and network tests.

## Baseline

On Linux x86_64, Linux 7.1.5, Zig 0.17.1 and crun 1.14.1, an unprivileged
account passed `zig build test` (7/7 build steps), the ReleaseSafe build and
`zig build test-alpine -Doptimize=ReleaseSafe` (Alpine 3.25.1). Fresh private
caches also received Alpine, nginx:alpine, postgres:17, redis:alpine,
debian:stable-slim and Ubuntu. A successful pull alone establishes no workload
compatibility.
