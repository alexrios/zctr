# Implementation and verification

**Experimental.** Verified means a real check passed for the scope named.
Implemented means code is present but verification is incomplete. Blocked
identifies a specific missing capability. Pending and In progress describe
remaining work.

## Baseline

On Linux x86_64, Linux 7.1.5, Zig 0.17.1 and crun 1.14.1, an unprivileged
account passed `zig build test` (7/7 build steps), the ReleaseSafe build and
`zig build test-alpine -Doptimize=ReleaseSafe` (Alpine 3.25.1). Fresh private
caches also received Alpine, nginx:alpine, postgres:17, redis:alpine,
debian:stable-slim and Ubuntu. A successful pull alone establishes no workload
compatibility.

| Milestone | Status | Scope |
| --- | --- | --- |
| 1 | Pending | PTYs, exec and attach |
| 2 | Pending | Runtime overrides |
| 3 | Pending | Connected rootless networks |
| 4 | Pending | Mounts and volumes |
| 5 | In progress | Verified baseline run, ps, stop, rm and runtime crash checks. Persistent definitions pending. |
| 6 | Pending | Single-ID baseline verified. Multiple IDs require a user session that permits the installed map helpers. |
| 7 | Pending | Session delegates memory, CPU and pids. No cpuset controller in the user subtree. |
| 8 | In progress | Baseline rejects UID 0, strips capabilities and enables no-new-privileges. |
| 9 | Pending | Anonymous pulls and integrity checks verified. |
| 10 | Pending | Health, restart and operational commands |
| 11 | Pending | Byte rotation and multiple readers verified. Structured logs pending. |
| 12 | Pending | Filesystem utilities |
| 13 | Pending | Named networks |
| 14 | Pending | Builder |
| 15 | Pending | Compose subset |
| 16 | Pending | CLI consistency |
| 17 | Pending | Performance measurements |
| 18 | In progress | Native baseline verified. Packaging, CI and additional checks pending. |

See [Roadmap](ROADMAP.md) for acceptance criteria.
