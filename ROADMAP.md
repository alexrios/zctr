# Roadmap and verification

**Experimental.** Each milestone has an acceptance test and a status.
Verified covers only the checks named. Implemented means code exists
and needs more testing. Blocked identifies a missing prerequisite.

| Milestone | Status | Acceptance test | Progress and evidence |
| --- | --- | --- | --- |
| 1. Interactive sessions | Pending | Run and attach to an Alpine PTY, resize it, interrupt an exec, restore the terminal and preserve exit codes. | PTYs, exec and attach |
| 2. Runtime options | Pending | Check image, file and CLI precedence, argv boundaries, working directory, hostname, identities and writable mount exceptions. | Runtime overrides |
| 3. Networking | Pending | Exercise pasta, DNS, outbound IP, none and host modes, multiple TCP/UDP loopback forwards, collisions and cleanup. | Connected rootless networks |
| 4. Storage | Pending | Mount read-only and writable paths, initialize volumes, reuse data, protect referenced volumes and bind sources. | Mounts and volumes |
| 5. Lifecycle | In progress | Recreate runtime state from persistent definitions, retain stopped changes and reconcile stale or concurrent operations. | Verified baseline run, ps, stop, rm and runtime crash checks. Persistent definitions pending. |
| 6. Identities | In progress | Verify single and subordinate mappings, named users, groups, keep-id, ownership, hard links and extended attributes with six image families. | Single-ID baseline verified. Multiple IDs require a user session that permits the installed map helpers. Verified same-layer hard links, filtered user attributes and `run --rm IMAGE true` with all six images. Service workloads pending. |
| 7. Resources | Pending | Read back effective cgroup v2 limits, test ulimits, inspect processes, accounting and OOM outcomes. | Session delegates memory, CPU and pids. No cpuset controller in the user subtree. |
| 8. Isolation | In progress | Check capabilities, no-new-privileges, seccomp, system paths, archive containment, private metadata and failure cleanup. | Baseline rejects UID 0, strips capabilities and enables no-new-privileges. |
| 9. Distribution | Pending | Round-trip OCI and Docker archives, select platforms, tag, inspect, transfer and deduplicate against a disposable authenticated registry. | Anonymous pulls and integrity checks verified. |
| 10. Operations | Pending | Check health and backoff, explicit stop semantics, history, system reporting, cleanup and opt-in user units. | Health, restart and operational commands |
| 11. Logs | Pending | Verify stream metadata, filters, retention, concurrent followers, lost records and compatibility under rotation. | Byte rotation and multiple readers verified. Structured logs pending. |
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
