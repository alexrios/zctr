# Roadmap

The goal is a rootless container engine for development and self-hosted Linux
services. Each row defines a testable outcome. See the [compatibility matrix](IMPLEMENTATION_STATUS.md)
for the current evidence, including work that still needs a suitable host.

| Milestone | Acceptance test |
| --- | --- |
| 1. Interactive sessions | Run and attach to an Alpine PTY, resize it, interrupt an exec, restore the terminal and preserve exit codes. |
| 2. Runtime options | Check image, file and CLI precedence, argv boundaries, working directory, hostname, identities and writable mount exceptions. |
| 3. Networking | Exercise pasta, DNS, outbound IP, none and host modes, multiple TCP/UDP loopback forwards, collisions and cleanup. |
| 4. Storage | Mount read-only and writable paths, initialize volumes, reuse data, protect referenced volumes and bind sources. |
| 5. Lifecycle | Recreate runtime state from persistent definitions, retain stopped changes and reconcile stale or concurrent operations. |
| 6. Identities | Verify single and subordinate mappings, named users, groups, keep-id, ownership, hard links and extended attributes with six image families. |
| 7. Resources | Read back effective cgroup v2 limits, test ulimits, inspect processes, accounting and OOM outcomes. |
| 8. Isolation | Check capabilities, no-new-privileges, seccomp, system paths, archive containment, private metadata and failure cleanup. |
| 9. Distribution | Round-trip OCI and Docker archives, select platforms, tag, inspect, transfer and deduplicate against a disposable authenticated registry. |
| 10. Operations | Check health and backoff, explicit stop semantics, history, system reporting, cleanup and opt-in user units. |
| 11. Logs | Verify stream metadata, filters, retention, concurrent followers, lost records and compatibility under rotation. |
| 12. Filesystems | Copy both ways, inspect changes and mounts, commit an image and compare immutable source trees. |
| 13. Named networks | Test membership, aliases, service discovery, separation, connect, disconnect and collection. |
| 14. Builds | Build a multi-stage context, run the image, reproduce the metadata and check cache hits, invalidation and pruning. |
| 15. Compose | Start an app with PostgreSQL and Redis, check discovery, health ordering, persistence, project ownership and teardown. |
| 16. CLI | Check discoverability, configuration, filtering, structured output, errors and shell completions. |
| 17. Performance | Measure cold and warm operations, concurrency, memory, logging, builds and collection on an identified machine. |
| 18. Release | Run regression and acceptance suites, reproduce release builds, distinguish native from cross-target checks and document installation and recovery. |

The implementation starts with persistence and process ownership because
restart, attach, network cleanup and filesystem utilities share those contracts.
Builds follow verified image import and snapshotting. Compose follows single
service orchestration and network tests.
