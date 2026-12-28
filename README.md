# zctr

**Experimental.** A Linux-only, rootless and daemonless container engine written
in Zig. Use trusted images and disposable data. The CLI and storage formats
can still change.

zctr builds, pulls and pushes OCI images, checks digests and runs containers through
crun with shared read-only layers, persistent OverlayFS writes, volumes,
interactive terminals, pasta, named networks, cgroup limits and bounded logs.
It can start multi-service projects from a Compose file.

```sh
mise install
mise run build
./zig-out/bin/zctr run --rm alpine cat /etc/alpine-release
```

Requires an unprivileged Linux account, user namespaces, OverlayFS, crun,
pasta and libarchive.so.13. Multi-user images need subordinate IDs and
the installed newuidmap and newgidmap helpers. Compose requires libyaml-0.so.2.

## Still to cover

- Independent external security review and recovery after a physical host reboot
- Live CPU affinity (`cpuset`) enforcement on a host that delegates `cpuset`, plus broader ARM64 service workloads
- Additional Compose directives, BuildKit/Dockerfile extensions and GPG or keyless OIDC image signing

## How it works

zctr checks image digests and atomically publishes layers in a per-user
cache. Readers hold a shared lock until they acquire an image lease.
Garbage collection takes an exclusive lock and preserves leased layers.

crun starts each workload in private namespaces. OverlayFS keeps writes
separate from read-only layers. Persistent containers keep their definitions
and writes if the runtime directory is lost. A lightweight subreaper
(`zctr-watch`) adopts detached workloads and rotates logs. Slow readers keep
their original files open across rotation and name reuse.

zctr rejects UID 0, checks process identity before sending signals and
publishes ports on loopback by default. It reports unavailable mappings
and limits without escalating privileges. Digests verify content integrity.
Choosing a trusted publisher is still the operator's responsibility.

[Install and upgrade](docs/install.md) · [CLI and configuration](docs/cli.md) · [Usage](docs/usage.md) · [Troubleshooting](docs/troubleshooting.md)

[Benchmarks](docs/performance.md) · [Roadmap and verification](ROADMAP.md) · [Release checklist](docs/release.md) · [AGPL-3.0-only](LICENSE)
