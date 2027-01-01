# zctr

**Experimental.** A Linux-only, rootless and daemonless container engine written
in Zig. Use trusted images and disposable data. The CLI and storage formats
can still change.

zctr builds, signs, pulls, copies and pushes Open Container Initiative (OCI)
and Docker images (from a Containerfile or scripted working containers),
manages multi-platform manifest lists, checks digests and runs containers
through statically linked
[libcrun](https://github.com/containers/crun) with shared read-only layers,
persistent OverlayFS writes, volumes, interactive terminals, `pasta` (from
[passt](https://passt.top/)), named dual-stack networks, cgroup limits,
bounded logs, an opt-in Docker Engine API, a `docker` CLI shim, and rootless
`--privileged` support for Docker-in-Docker and Kubernetes-in-Docker (`kind`).
It also runs multi-service projects from a Compose file.

```sh
# Debian/Ubuntu (.deb with bundled AppArmor userns profile, starting with v0.8.0)
ARCH=$(dpkg --print-architecture)
curl -fsSLO "https://github.com/alexrios/zctr/releases/download/v0.11.0/zctr_0.11.0_linux_${ARCH}.deb"
sudo apt install "./zctr_0.11.0_linux_${ARCH}.deb"

# Homebrew on Linux (x86_64 and aarch64 static binary)
brew install alexrios/tap/zctr

# Or install the latest static binary from GitHub Releases
curl -fsSL https://raw.githubusercontent.com/alexrios/zctr/main/scripts/install.sh | sh

zctr run --rm alpine cat /etc/alpine-release
```

Prebuilt static Linux binaries (`amd64` and `arm64`, linked against `musl` with
`libcrun`, `libocispec`, `json-c`, `libcap`, `libseccomp`, `BLAKE3`,
`libarchive`, `libyaml`, `zlib` and `zstd` bundled — see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)) and native `.deb` packages
(starting with `v0.8.0`, bundling shell completions, docs and the Ubuntu
AppArmor `userns` profile — see
[Install and upgrade](docs/install.md#debian-and-ubuntu-deb)) are published on
[GitHub Releases](https://github.com/alexrios/zctr/releases). To build from
source instead, run `mise trust && mise install && mise run build`.

Requires an unprivileged Linux account, user namespaces, OverlayFS and
`pasta` (from `passt`). Multi-user images need subordinate IDs in `/etc/subuid`
and `/etc/subgid` plus `/usr/bin/newuidmap` and `/usr/bin/newgidmap`. No `crun`
binary or shared libraries are required on the host.

## Still to cover

- Independent external security review and recovery after a physical host reboot
- Rekor transparency-log inclusion proofs (Signed Certificate Timestamp / SCT verification) and PKCS#11 (hardware security token) signing
- Multi-host/swarm scheduling and remote build contexts

## How it works

```mermaid
flowchart LR
  CLI["zctr CLI / docker shim"] --> CORE["zctr engine"]
  API["Optional: zctr api serve"] --> CORE
  CORE --> WATCH["zctr-watch (subreaper)"]
  CORE --> HEALTH["zctr-health"]
  CORE --> LINKS["__links (TUN switch)"]
  CORE --> PASTA["pasta (network)"]
  WATCH --> CRUN["Embedded libcrun 1.32"]
  CRUN --> XDG["4 XDG roots (config, cache, data, runtime)"]
```

See [CLI and configuration](docs/cli.md), [Engine API](docs/api.md),
[Containers and storage](docs/usage.md#storage-and-locks), and
[Named networks](docs/networks.md) for details.

zctr checks image digests and atomically publishes layers in a per-user
cache. Readers hold a shared lock until they acquire an image lease.
Garbage collection takes an exclusive lock and preserves leased layers.

crun starts each workload in private namespaces. OverlayFS keeps writes
separate from read-only layers. Persistent containers keep their definitions
and writes if the runtime directory is lost. For detached runs, the single `zctr` executable re-execs itself as a Linux
child subreaper (`PR_SET_CHILD_SUBREAPER`, process name `zctr-watch`) to adopt
workloads and rotate logs, alongside optional `zctr-health` monitors and
per-container `__links` TUN/DNS helpers storing state under the four XDG Base
Directory roots (`config`, `cache`, `data`, `runtime`; see
[internal helpers](docs/cli.md#internal-helper-entry-points-unstable)). Slow readers keep their original files open across rotation and
name reuse.

zctr rejects UID 0, checks process identity before sending signals and
publishes ports on loopback by default. It reports unavailable mappings
and limits without escalating privileges. Digests verify content integrity,
and optional `policy.json` rules (ECDSA P-256 sigstore, keyless
OpenID Connect (OIDC) / Fulcio X.509 and detached GPG signatures) gate
uncached or `--pull=always` registry pulls plus `copy` and `sync`. Cached
`--pull=missing` hits are not re-evaluated unless `--pull=always` is used,
and local `load` or `import` archives bypass `policy.json`. Choosing a
trusted publisher is still the operator's responsibility.

[Install and upgrade](docs/install.md) · [CLI and configuration](docs/cli.md) · [Containers and storage](docs/usage.md) · [Images and signing](docs/images.md) · [Builds](docs/build.md)

[Container filesystems](docs/filesystems.md) · [Named networks](docs/networks.md) · [Compose](docs/compose.md) · [Engine API](docs/api.md) · [Operations](docs/operations.md) · [Troubleshooting](docs/troubleshooting.md)

[Benchmarks](docs/performance.md) · [Roadmap and verification](ROADMAP.md) · [Release checklist](docs/release.md) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [AGPL-3.0-only](LICENSE)
