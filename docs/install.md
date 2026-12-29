# Install and upgrade

zctr is experimental. Use a regular Linux account and trusted images. Test
with disposable data before relying on the engine for a service.

## Host requirements

| Workload | Prerequisites |
| --- | --- |
| CLI and packaged binary | Linux x86_64 or aarch64, glibc 2.36 or newer and a writable user home. Source builds use the host C library. |
| Containers | [crun](https://github.com/containers/crun) on `PATH` with seccomp, unprivileged user and mount namespaces, pidfds, `close_range` and `openat2`. |
| OCI images | `libarchive.so.13`, OverlayFS with `userxattr` and whiteout support, and a local filesystem with user extended attributes. Public HTTPS registries require CA certificates. |
| Default network | `pasta` from [passt](https://passt.top/) on `PATH`, network namespaces and access to `/dev/net/tun`. Use `--network=none` for offline runs. |
| Multiple identities | Subordinate ranges in `/etc/subuid` and `/etc/subgid` matching the account name in `/etc/passwd` (or the numeric UID when absent from `/etc/passwd`), executable `/usr/bin/newuidmap` and `/usr/bin/newgidmap`, and a session without `NoNewPrivs`. `--userns=keep-id` also requires `UID < subuid_count` and `0 < GID < subgid_count`. |
| Resource limits, pause and stats | A delegated cgroup v2 subtree with the requested controllers. |
| Compose | `libyaml-0.so.2`. See [supported fields](compose.md#supported-fields). |

The developer workstation used Linux 7.1.5, ext4, crun 1.14.1, passt
20240220, libarchive 3.7.2 and libyaml 0.2.5. An older kernel or different
distribution may lack specific features. zctr does not change host policy.
`zctr` ships as a single executable; internal helpers such as the detached
subreaper (`zctr-watch`) and health monitor (`zctr-health`) re-exec
`/proc/self/exe` rather than installing separate binaries.

## Build from source

Install [mise](https://mise.jdx.dev/getting-started.html) for the user
account. The repository pins Zig in mise.toml. Review the file before
trusting it in a new checkout.

```sh
git clone https://github.com/alexrios/zctr.git
cd zctr
mise trust
mise install
mise run build
./zig-out/bin/zctr version
./zig-out/bin/zctr system info
```

Install the native build in a directory on the account's PATH. The example
uses a temporary file so the installed executable changes in one rename.

```sh
mkdir -p "$HOME/.local/bin"
candidate=$(mktemp "$HOME/.local/bin/.zctr.XXXXXXXX")
install -m 0755 zig-out/bin/zctr "$candidate"
mv -f "$candidate" "$HOME/.local/bin/zctr"
export PATH="$HOME/.local/bin:$PATH"
zctr run --rm --network=none alpine cat /etc/alpine-release
```

The first run pulls Alpine through the host. The container itself stays
offline. To verify networking separately, run `zctr run --rm alpine ip addr`.
No background service or system installation is required.

## Build and check the packages

```sh
mise run test-release
cd zig-out/release
sha256sum --check SHA256SUMS
tar -xzf "zctr-linux-$(uname -m).tar.gz"
"./zctr-linux-$(uname -m)/bin/zctr" version
```

Each archive contains a stripped ReleaseSafe binary for the baseline CPU,
the license and documentation. To install from that directory, substitute
`"zctr-linux-$(uname -m)/bin/zctr"` for the source in the install command.
`SHA256SUMS` checks archive integrity against corruption; verify publisher
authenticity out-of-band before using any archive from another machine.
No dependency is bundled with the executable.

## Upgrade

1. Record `zctr version`, `zctr ps -a`, `zctr images` and `zctr volume ls`.
   Stop managed workloads through their owner, including any enabled user
   units (`systemctl --user stop zctr-*.service`). Preserve application
   data with application-aware backups.
2. Save the old executable and private configuration. Keep persistent
   definitions, writable layers, volume data and the referenced image cache
   together. Preserve numeric ownership, hard links and extended attributes.
   Some volume contents may belong to subordinate IDs. Keep backups private.
3. Build and test the new version separately. Replace the executable using
   the atomic install above. Keep the same XDG paths and user mappings. If
   the installed path changed, regenerate user units and run
   `systemctl --user daemon-reload`.
4. Check `zctr config show`, `zctr system info` and `zctr ps -a`. Start
   one known container (or user unit) and check the application's health
   and data before resuming the remaining services. Pre-login boot startup
   after a physical reboot requires `loginctl` lingering configured on the
   host.

The engine reads older image references, layers and single-file pre-rotation
logs. Containers created before commit `c96e563` (runtime-only records without
`$XDG_DATA_HOME/zctr/containers/<id>` definitions) can be stopped and removed,
but return `LegacyContainerNotRestartable` on `start`; recreate them from the
original image and launch options. Experimental formats may change. If a
rollback is necessary, stop the newer version and restore the matching binary
and backup together. Removing the executable leaves data in place.

See [configuration](cli.md#defaults), [storage locations](usage.md#storage-and-locks),
[recovery](troubleshooting.md) and the [release checklist](release.md).
