# zctr

**Experimental.** A Linux-only, rootless and daemonless container engine written
in Zig. Use trusted images and disposable data. The CLI and storage formats
can still change.

zctr pulls public OCI images, checks digests and runs containers through
crun with shared read-only image layers, private OverlayFS writes and bounded
detached logs.

```sh
mise install
mise run build
./zig-out/bin/zctr run --rm alpine cat /etc/alpine-release
```

Requires an unprivileged Linux account, user namespaces, OverlayFS and crun.

## Still to cover

- Interactive terminals, exec, attach and runtime overrides
- Networking, port publishing, persistent containers and volumes
- Subordinate IDs, cgroups v2, seccomp and workload isolation
- Private registries, image transfer, builds and Compose
- Health checks, restart policies, richer logs and filesystem tools
- Cross-architecture testing, benchmarks and release packaging

[Usage](docs/usage.md) · [Roadmap](ROADMAP.md) · [Verification](IMPLEMENTATION_STATUS.md) · [AGPL-3.0-only](LICENSE)
