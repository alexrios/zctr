# Install and upgrade

zctr is experimental. Use a regular Linux account and trusted images. Test
with disposable data before relying on the engine for a service.

## Host requirements

| Workload | Prerequisites |
| --- | --- |
| CLI and packaged binary | Linux x86_64 or aarch64 and a writable user home. Release and default builds produce a single static `musl` executable with no host shared-library dependencies. |
| Containers | Built in (`libcrun` 1.32 is statically linked into `zctr`); requires seccomp, unprivileged user and mount namespaces, pidfds, `close_range` and `openat2`. |
| OCI images | OverlayFS with `userxattr` and whiteout support, and a local filesystem with user extended attributes. Public HTTPS registries require CA certificates. (`libarchive`, `zlib` and `zstd` are statically linked into `zctr`.) |
| Default network | `pasta` from [passt](https://passt.top/) on `PATH`, network namespaces and access to `/dev/net/tun`. Use `--network=none` for offline runs. |
| Multiple identities | Subordinate ranges in `/etc/subuid` and `/etc/subgid` matching the account name in `/etc/passwd` (or the numeric UID when absent from `/etc/passwd`), executable `/usr/bin/newuidmap` and `/usr/bin/newgidmap`, and a session without `NoNewPrivs`. `--userns=keep-id` also requires `UID < subuid_count` and `0 < GID < subgid_count`. |
| Resource limits, pause and stats | A delegated cgroup v2 subtree with the requested controllers. |
| Compose | Built in (`libyaml` is statically linked into `zctr`). See [supported fields](compose.md#supported-fields). |

The developer workstation used Linux 7.1.5, ext4 and `passt 20240220`.
`build.zig` statically compiles the pinned C dependencies into the `musl`
binary (exact versions and licenses in
[THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)). An older kernel or
different distribution may lack specific features. The `zctr` binary does not
change host policy; the `.deb` package installs `/etc/apparmor.d/zctr`. `zctr`
ships as a single executable; internal helpers such as the
detached subreaper (`zctr-watch`) and health monitor (`zctr-health`) re-exec
`/proc/self/exe` rather than installing separate binaries.

## Install prebuilt packages and binaries

### Debian and Ubuntu (`.deb`)

Native `.deb` packages are published starting with `v0.8.0` (adjust `VERSION`
below for newer releases). Download
`zctr_<version>_linux_<amd64|arm64>.deb` and `checksums.txt` from
[GitHub Releases](https://github.com/alexrios/zctr/releases), verify the
SHA-256 checksum and install with `apt`:

```sh
VERSION=0.11.0
ARCH=$(dpkg --print-architecture)
curl -fsSLO "https://github.com/alexrios/zctr/releases/download/v${VERSION}/zctr_${VERSION}_linux_${ARCH}.deb"
curl -fsSLO "https://github.com/alexrios/zctr/releases/download/v${VERSION}/checksums.txt"
sha256sum --ignore-missing --check checksums.txt
sudo apt install "./zctr_${VERSION}_linux_${ARCH}.deb"
```

The `.deb` package installs `/usr/bin/zctr`, shell completions (`bash`, `zsh`
and `fish`), documentation under `/usr/share/doc/zctr/` (including `docs/`),
and the AppArmor profile at `/etc/apparmor.d/zctr` (using `abi <abi/4.0>,`
and `flags=(unconfined)` — it grants `userns` without sandboxing `zctr`
itself; container isolation still relies on namespaces, seccomp and
`NoNewPrivs`). Using `apt install ./zctr_...deb` pulls recommended packages
(`passt`, `uidmap` and `ca-certificates`); `dpkg -i` skips `Recommends`. It
also suggests `gnupg`. CI does not test `apt install` dependency resolution or
`pasta` enforce-mode signaling under the `.deb` profile.

On hosts with `/etc/apparmor.d/abi/4.0` (such as Ubuntu 24.04+ and Debian
13+), `postinst` creates `/etc/apparmor.d/local/zctr` and runs
`apparmor_parser -r -T -W /etc/apparmor.d/zctr || true` when AppArmor is
active (check `sudo aa-status` to confirm `zctr` is loaded). On AppArmor 3.x
hosts without `abi/4.0` (such as Debian 12 and Ubuntu 22.04), `postinst`
creates `/etc/apparmor.d/disable/zctr -> ../zctr` so `apparmor.service` does
not fail on reload or reboot, and removes that symlink on `configure` after a
dist-upgrade adds `abi/4.0`. If `pasta` runs in `enforce` mode on your Ubuntu
release, see the [`local/pasta` note](#ubuntu-apparmor-user-namespaces) below
(it applies to `.deb` installs too).

`sudo dpkg -r zctr` removes `/usr/bin/zctr` and unloads the active profile
while retaining `/etc/apparmor.d/zctr`. `sudo dpkg --purge zctr` removes the
package, `/etc/apparmor.d/zctr`, `/etc/apparmor.d/local/zctr` (including any
local overrides placed there), disable symlinks and AppArmor cache files.

### Homebrew (Linux x86_64 and aarch64)

```sh
brew install alexrios/tap/zctr
zctr version
zctr system info
```

Homebrew installs the static `zctr` executable and shell completions (`bash`,
`zsh` and `fish`) from [`alexrios/homebrew-tap`](https://github.com/alexrios/homebrew-tap).

### Install script (GitHub Releases)

Download, verify SHA-256 against `checksums.txt` and atomically install the
latest static Linux binary (`x86_64` or `aarch64`) into `$HOME/.local/bin`:

```sh
curl -fsSL https://raw.githubusercontent.com/alexrios/zctr/main/scripts/install.sh | sh
```

Set `ZCTR_VERSION` (for example `ZCTR_VERSION=0.11.0`) to pin a release or
`ZCTR_INSTALL_DIR` to change the target directory.

### GitHub Releases (manual)

Download the matching `zctr_<version>_linux_<amd64|arm64>.tar.gz` and
`checksums.txt` from [GitHub Releases](https://github.com/alexrios/zctr/releases),
verify the SHA-256 checksum and install `zctr` atomically onto `PATH`:

```sh
VERSION=0.11.0
case "$(uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;;
esac
sha256sum --ignore-missing --check checksums.txt
mkdir -p "$HOME/.local/bin"
candidate=$(mktemp "$HOME/.local/bin/.zctr.XXXXXXXX")
tar -xOzf "zctr_${VERSION}_linux_${ARCH}.tar.gz" zctr > "$candidate"
chmod 0755 "$candidate"
mv -f "$candidate" "$HOME/.local/bin/zctr"
```

## Optional host setup

These host-level settings apply to both prebuilt and source installs.

### Ubuntu AppArmor user namespaces

On Ubuntu hosts with `kernel.apparmor_restrict_unprivileged_userns = 1`,
`zctr run` fails with `IdMappingFailed` until an AppArmor profile grants
`userns` to the installed binary. The profile uses `flags=(unconfined)` to
assign the named label `zctr` and allow `userns` without sandboxing `zctr`
itself. The `.deb` package installs and loads `/etc/apparmor.d/zctr` for
`/usr/bin/zctr` **exclusively**: if a second binary (such as
`$HOME/.local/bin/zctr` or a Homebrew build) shadows `/usr/bin/zctr` earlier
on `PATH`, it will still fail with `PermissionDenied` / `IdMappingFailed`
until `command -v zctr` matches the profiled path. Use the manual profile
below for `$HOME/.local/bin/zctr`, Homebrew/Linuxbrew or source installs
(remove the manual `/etc/apparmor.d/zctr` before switching to the `.deb`
package, since non-interactive `dpkg` keeps modified conffiles):

```sh
ZCTR_BIN="$(command -v zctr)"
sudo tee /etc/apparmor.d/zctr >/dev/null <<EOF
abi <abi/4.0>,
include <tunables/global>

profile zctr $ZCTR_BIN flags=(unconfined) {
  userns,

  include if exists <local/zctr>
}
EOF
sudo apparmor_parser -r /etc/apparmor.d/zctr
```

On Ubuntu releases where `/etc/apparmor.d/usr.bin.pasta` runs `pasta` in
`enforce` mode (for example Ubuntu 26.04; Ubuntu 24.04's `passt` package ships
`usr.bin.passt` rather than `usr.bin.pasta`) and omits `<local/pasta>`, `pasta`
can reject signals from **any** install using the named `profile zctr`
(including the `.deb` package), logging
`apparmor="DENIED" operation="signal" profile="pasta" peer="zctr"`. Write the
receive rule to `/etc/apparmor.d/local/pasta`, add an include to the
distro-owned `/etc/apparmor.d/usr.bin.pasta` only if missing (future
`passt` upgrades may prompt about the modified conffile), and reload it:

```sh
sudo mkdir -p /etc/apparmor.d/local
echo 'signal (receive) set=(term kill) peer=zctr,' | sudo tee /etc/apparmor.d/local/pasta >/dev/null
if ! sudo grep -Fq 'include if exists <local/pasta>' /etc/apparmor.d/usr.bin.pasta; then
  sudo sed -i '$s|^}$|  include if exists <local/pasta>\n}|' /etc/apparmor.d/usr.bin.pasta
fi
sudo apparmor_parser -r /etc/apparmor.d/usr.bin.pasta
```

### systemd cgroup v2 `cpuset` delegation

`systemd` delegates `cpu memory pids` to `user@.service` by default. To enable
`--cpuset-cpus` and `--cpuset-mems` without restarting your login session:

```sh
sudo mkdir -p /etc/systemd/system/user@.service.d
printf '[Service]\nDelegate=cpu cpuset io memory pids\n' | sudo tee /etc/systemd/system/user@.service.d/delegate.conf >/dev/null
sudo systemctl daemon-reload
systemctl --user daemon-reexec
systemd-run --user --scope -q -p Delegate=yes true
```

## Build from source

Install [mise](https://mise.jdx.dev/getting-started.html) for the user
account. The repository pins Zig in `mise.toml`. Review the file before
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

## Build and check release snapshots locally

```sh
mise run test-release
ls -la dist/
```

GoReleaser cross-compiles stripped `ReleaseSafe` static `musl` binaries for
`x86_64` and `aarch64` (`-Dcpu=baseline`), generates shell completions via
`zig build completions`, writes `dist/zctr_<version>_linux_<amd64|arm64>.tar.gz`,
`dist/zctr_<version>_linux_<amd64|arm64>.deb`, `dist/checksums.txt` and
`dist/homebrew/Casks/zctr.rb`, and runs `tests/release.sh`. That script checks
checksums, headers and byte-identical ELF payloads for both `.tar.gz` and `.deb`
targets, runs `apparmor_parser -QT` on the native `.deb` when `apparmor_parser`
and `/etc/apparmor.d/abi/4.0` are present, and executes CLI smoke tests against
the native `.tar.gz` binary.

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
   the atomic install above, or upgrade the `.deb` package with a downloaded
   file (`sudo apt install "./zctr_<version>_linux_<arch>.deb"`; there is no
   APT repository). Remove any prior manual `/etc/apparmor.d/zctr` before
   switching from a tarball/Homebrew install to `.deb`. If the installed path
   changed, regenerate user units and run `systemctl --user daemon-reload`.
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
and backup together (or downgrade via
`sudo apt install "./zctr_<old>_linux_<arch>.deb"`). `dpkg -r zctr` retains
`/etc/apparmor.d/zctr`; `dpkg --purge zctr` removes it along with
`/etc/apparmor.d/local/zctr`. Removing the executable leaves data in place.

See [configuration](cli.md#defaults), [storage locations](usage.md#storage-and-locks),
[recovery](troubleshooting.md) and the [release checklist](release.md).
