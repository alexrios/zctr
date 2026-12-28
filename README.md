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

- Further isolation and recovery testing
- More Compose directives and build instructions
- Cross-architecture testing and release packaging

## How it works

Zig checks image digests and atomically publishes layers in a per-user
cache. Each container mounts those layers read-only in a private mount
namespace. OverlayFS isolates writes. Image leases protect shared data from
garbage collection. crun starts the workload and a per-container helper
rotates detached logs.

zctr rejects UID 0. It checks runtime identity before sending signals and
never falls back to privileged execution. Digests check content integrity.
Choosing a trusted publisher is still the operator's responsibility.

[CLI and configuration](docs/cli.md) · [Usage](docs/usage.md) · [Images](docs/images.md) · [Builds](docs/build.md) · [Compose](docs/compose.md) · [Filesystems](docs/filesystems.md) · [Operations](docs/operations.md) · [Networks](docs/networks.md) · [Benchmarks](docs/performance.md) · [Roadmap and verification](ROADMAP.md) · [AGPL-3.0-only](LICENSE)
