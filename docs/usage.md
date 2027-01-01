# Running and managing containers

`zctr` runs foreground and detached rootless Linux containers through
statically linked `libcrun` without a background daemon. Every command rejects
UID 0. See
[Install and upgrade](install.md) for kernel, library and binary setup, and
[CLI and configuration](cli.md) for the full command index.

## First runs

By default, image runs use `pasta` networking (requiring `pasta` on `PATH` and
access to `/dev/net/tun`). Pass `--network=none` when running offline or in
an environment without `/dev/net/tun`.

```sh
zctr run --rm docker.io/library/alpine:latest uname -a
zctr run --rm --network=none --pull=never alpine cat /etc/alpine-release
```

The first command that needs an uncached image downloads it (`--pull=missing`
by default). Short names such as `alpine` expand to
`docker.io/library/alpine:latest`, and progress goes to stderr. Capture the
pinned reference printed by `zctr pull` to run an immutable digest offline:

```sh
image=$(zctr pull alpine)
zctr run --rm --network=none --pull=never "$image" sh -ec '
  id
  cat /proc/self/uid_map /proc/self/gid_map
  grep -E "CapEff|NoNewPrivs" /proc/self/status
'
```

## Sessions and runtime options

```sh
zctr run --rm -it alpine sh
zctr run -dit --name console alpine sh
zctr attach console
zctr exec -it console sh
zctr exec -d -w /tmp console touch /tmp/ready
zctr exec -e MESSAGE=hello -u 0:0 console sh -c 'echo "$MESSAGE"'
zctr rm -f console
```

Use `Ctrl-P Ctrl-Q` to leave an attached session. `attach` replays retained
output before following it, and a TTY merges stdout and stderr. The
supervisor keeps stdin open for detached `-i` sessions; foreground runs
keep inherited stdin. `exec` reads stdin with `-i` or `-t`, and supports
`-d` (`--detach`) for background commands (combining `-d` and `-t` fails
with `DetachedExecTtyUnsupported`). Engine errors return `125`; foreground
commands propagate the workload's exit status.

Put all engine options before `IMAGE` or `--rootfs DIR`. Arguments after
`IMAGE` replace image `Cmd` and follow image `Entrypoint`; `--entrypoint CMD`
replaces both (an empty string clears the entrypoint). `-w` (`--workdir`)
overrides `WorkingDir`, and `--hostname` (`-h`) overrides the default
container hostname (`zctr`).

Environment precedence, `config.json` defaults and `--env-file` syntax (`<= 1 MiB`
regular non-symlink files, leading spaces/tabs trimmed) are documented in
[CLI defaults](cli.md#defaults). When an image defines no `Env`, `zctr` sets
`PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`, and `-t` (`--tty`) sets
`TERM=xterm` if `TERM` is unset. `inspect` omits environment values, whereas
the private container definition on disk stores them in plaintext.

Use `--read-only` for an immutable root view, `--shm-size SIZE` to size
`/dev/shm` (default `64m`), and repeat
`--tmpfs /path:size=8m,mode=1777,noexec` for writable scratch space (default
`size=64m` when omitted). A local `--rootfs DIR` is always mounted read-only,
defaults to `--network=none` and `--userns=single`, and requires a non-`/`
directory owned by the calling UID (`RootfsMustBeOwnedByCaller`, verified by
device and inode at startup via `RootfsChanged`). Provide `dev`, `proc` and
`tmp` mountpoints inside `DIR` plus an explicit command:

```sh
rootfs=$(mktemp -d)
mkdir -p "$rootfs/bin" "$rootfs/dev" "$rootfs/proc" "$rootfs/tmp"
cp "$(command -v busybox)" "$rootfs/bin/busybox"
zctr run --rm --rootfs "$rootfs" /bin/busybox uname -s
rm -rf "$rootfs"
```

## Lifecycle

```sh
zctr create --name worker alpine sleep 300
zctr start worker
zctr ps -a
zctr exec worker id
zctr stop -t 2 worker
zctr start worker
zctr restart worker
zctr rename worker old-worker
zctr kill -s KILL old-worker
zctr wait old-worker
zctr inspect old-worker
zctr rm old-worker
```

Address containers by name, full 32-character hex ID or a unique ID prefix of
at least 4 characters. Names start with an ASCII letter or digit and allow
letters, digits, `.`, `_` and `-` up to 63 characters. `start -a` (`--attach`)
runs attached. `stop` sends `--stop-signal`, the image `StopSignal` or
`SIGTERM`, then escalates to `SIGKILL` after the container's `--stop-timeout`
seconds (default `3`) or `-t` (`--time`) `SECONDS` passed to `zctr stop`
(`-t 0` skips the grace period). After `SIGKILL`, `zctr` waits up to `10s` for
process exit and up to `10s` for supervisor/helper teardown (`waitIdle`,
failing with `ContainerStopTimeout` if exceeded), bounding `pasta` teardown
to `1s` after `SIGTERM` before `SIGKILL`. `rm -f` stops before removal. `wait` prints
the exit code, and `inspect` timestamps are Unix milliseconds.

`--rm` always selects ephemeral storage (and cannot be combined with a
restart policy other than `no`, which returns `AutoRemoveWithRestart`).
Without `--rm`, a container is ephemeral only when it is a foreground `run`
with `--restart=no` that is either unnamed or uses `--rootfs`. All `create`
definitions (including `create --rm`, which stores `auto_remove: true` on the
definition, uses an ephemeral `tmpfs` writable layer instead of persistent
`upper`/`work`, and deletes the definition on exit — see
[Labels and `create --rm`](api.md#labels-and-create---rm)), detached runs
(`-d`), named image runs and runs with a non-`no` `--restart` policy persist
their definitions in `$XDG_DATA_HOME/zctr/containers/<id>` (along with
OverlayFS `upper` and `work` directories for non-`--rm` image-backed
containers).

An intact persistent definition can start again if `$XDG_RUNTIME_DIR` is
lost, though ephemeral runtime logs are not recoverable. Pre-`c96e563`
runtime-only containers lack persistent definitions: they can be stopped and
removed, and return `LegacyContainerNotRestartable` on `start`. See
[Container filesystems](filesystems.md) for `cp`, `diff`, `mount`, `commit`
and `export`, and [Operations](operations.md) for `--restart` policies,
health checks, `systemctl --user` units and `events`.

## Storage and locks

All engine state lives in private (`0700`/`0600`) per-user directories:

| Directory | Default fallback | Contents |
| --- | --- | --- |
| `$XDG_CONFIG_HOME/zctr` | `$HOME/.config/zctr` | `config.json` defaults, per-registry `auth-<sha256>.json` and `registries.json` credentials, optional `policy.json` trust rules |
| `$XDG_CACHE_HOME/zctr` | `$HOME/.cache/zctr` | SHA-256 blobs (`blobs/sha256`), tag/digest pointers (`names`, `refs`), unpacked DiffID trees (`layers/v1`), build cache (`build-v1`), persistent BuildKit cache mounts (`build-mounts`, see [Builds](build.md)), container image leases (`leases`) |
| `$XDG_DATA_HOME/zctr` | `$HOME/.local/share/zctr` | Persistent definitions and OverlayFS `upper`/`work` trees (`containers`), named/anonymous `volumes`, named `networks`, Compose project locks (`projects`), lifecycle history (`events.jsonl`, `events.1.jsonl`) |
| `$XDG_RUNTIME_DIR/zctr` | `/tmp/zctr-runtime-<UID>` | Active OCI bundles, `crun` state, attach sockets, rotated detached logs, and per-container `health.lock` / `links.lock` (`containers`), peer datagram sockets and slot leases (`links`), Compose config/secret staging (`compose-resources`), stateless `copy`/`sync` staging (`copy-<nonce>`), optional API socket (`docker.sock`; API working scratch lives in sibling `$XDG_RUNTIME_DIR/zctr-api-work`, see [Engine API](api.md)) |

Every directory is checked for caller UID ownership and restricted permissions
(`UnsafeRuntimeDirectory`). On shared hosts where `XDG_RUNTIME_DIR` is unset,
set a private `XDG_RUNTIME_DIR` so another local account cannot pre-create
`/tmp/zctr-runtime-<UID>` and block startup.

Concurrent CLI invocations coordinate without a daemon through five `flock`
scopes:

1. **Image cache and leases**: pulls and container startups take a shared lock
   on `$XDG_CACHE_HOME/zctr`, record a shared lease on `leases/<id>` and lock
   `.<diffid>.lock` only while unpacking a missing layer; `rmi`, `gc` and
   `builder prune` take an exclusive cache lock.
2. **Container catalog and lifetime**: `$XDG_DATA_HOME/zctr/containers`
   serializes name/ID creation, lookup, volume catalog mutations and named
   network changes; the active supervisor holds a non-blocking exclusive lock
   on `containers/<id>` (`ContainerBusy`), filesystem commands lock
   `containers/<id>/filesystem.lock` (`FilesystemBusy`), and bundle startup
   locks `$XDG_RUNTIME_DIR/zctr/containers/<id>`.
3. **Volumes**: first-use volume initialization locks
   `$XDG_DATA_HOME/zctr/volumes/<name>/volume.json` exclusively while
   populating `data`, whereas `volume create`, `volume rm` and `volume prune`
   serialize under `$XDG_DATA_HOME/zctr/containers`.
4. **Named networks**: each attached container runs its own `zctr __links`
   helper locking `$XDG_RUNTIME_DIR/zctr/containers/<id>/links.lock` (there is
   no shared network daemon) and holds a non-blocking exclusive endpoint slot
   lease on `$XDG_RUNTIME_DIR/zctr/links/<network-key>/<slot>.member`
   alongside `<slot>.sock`, while persistent network definitions and address
   reservations serialize under `$XDG_DATA_HOME/zctr/containers`.
5. **Compose, health and events**: Compose locks
   `$XDG_DATA_HOME/zctr/projects/<owner>` exclusively, event history locks
   `$XDG_DATA_HOME/zctr` itself (exclusive on append to `events.jsonl`, shared
   on `zctr events` reads), and each container health probe locks
   `$XDG_RUNTIME_DIR/zctr/containers/<id>/health.lock` (`ProbeBusy`).

### Writable image runs

Each image container mounts a private [OverlayFS](https://docs.kernel.org/filesystems/overlayfs.html)
tree inside its own user and mount namespaces with `MS_PRIVATE` propagation
(non-`--privileged` containers stay `rootfsPropagation: "private"`, while
`--privileged` sets `rootfsPropagation: "shared"`).
Shared `layers/v1/<DiffID>/rootfs` directories are bound read-only; persistent
containers place `upper` and `work` under `$XDG_DATA_HOME/zctr/containers/<id>`,
while `--rm` and ephemeral runs use `tmpfs`.

At startup, `zctr` calls `close_range(3, -1, CLOEXEC)` so inherited file
descriptors never leak across subprocess boundaries; internal helpers opt
specific descriptors back in explicitly before exec.

`zctr` ships as one binary. For detached runs, it re-execs `/proc/self/exe`
as a Linux child subreaper (`zctr-watch`) and starts the workload via embedded
`libcrun` in detached mode; the launcher exits once the PID file is written,
leaving `zctr-watch` (plus `pasta` when pasta networking is active) to adopt
the workload, rotate logs and record exit status.

## Networking

Image runs use `pasta` in a private network namespace by default.
`--network=none` keeps only loopback, and `--network=host` shares the host
network namespace. Local `--rootfs` runs default to `none` unless ports are
published. Automatic port forwarding in `pasta` is disabled; `zctr` writes a
read-only `/etc/resolv.conf` when connected and configures IPv6
[duplicate address detection](https://docs.kernel.org/networking/ip-sysctl.html)
inside the container namespace without altering host sysctls.

```sh
zctr run --rm alpine wget -qO- https://example.com
zctr run -d --name web -p 8080:80 -p 127.0.0.1::8081 nginx:alpine
zctr port web
zctr port web 80/tcp
zctr rm -f web
```

Repeat `-p` or `--publish [ADDRESS:][HOST_PORT:]CONTAINER_PORT[/tcp|udp]` up
to 128 mappings (`TooManyPorts`). `ADDRESS` defaults to `127.0.0.1`; omitting
`HOST_PORT` (such as `127.0.0.1::80`, `:80`, or the two-part
`ADDRESS:CONTAINER_PORT` form `127.0.0.1:80/tcp` / `[::1]:80/udp` with
case-insensitive protocol) or setting `0` selects an ephemeral host port
reported by `zctr port`. Specify a non-loopback address
only when external access is intended. Pass `--add-host HOST:IP` (repeatable,
supporting IPv4/IPv6 literals or `host-gateway`; ignored on `--rootfs` runs) or
`--host-gateway` to add `/etc/hosts` entries and opt into `pasta` host-gateway
access (`pasta --no-map-gw`, which blocks host loopback via the gateway IP,
stays enabled by default). When ports are published (`-p`), `zctr` probes
`pasta --help` and passes `--host-lo-to-ns-lo` when supported so host-loopback
forwards target container loopback (`127.0.0.1`/`::1`, making loopback-only
listeners reachable on published host ports); older `passt` builds (such as
Ubuntu 24.04's `0.0~git20240220`) omit this flag and fall back to default
`pasta` routing. For private dual-stack IPv4/IPv6 networks, aliases
and internal DNS (`127.0.0.11`), see [Named networks](networks.md).

## Mounts and volumes

```sh
zctr volume create pgdata
zctr run -d --name database --env-file ./postgres.env \
  -v pgdata:/var/lib/postgresql/data -p 127.0.0.1::5432 postgres:17
zctr volume inspect pgdata
zctr volume ls
zctr stop database
zctr rm database
zctr run --rm --mount type=volume,src=pgdata,dst=/data,ro alpine ls /data
zctr run --rm -v "$PWD:/src:ro" alpine ls /src
```

A named volume is created on demand under `$XDG_DATA_HOME/zctr/volumes` and
persists until explicitly removed. `-v /data` and unoverridden image
`Volumes` allocate anonymous volumes (released automatically on `--rm` when
unshared). On first use, `zctr` copies existing image directory contents into
the volume with mapped ownership unless `volume-nocopy` or `:nocopy` is set.

A bind source must be an existing file or directory (an absolute path or `./`
prefix in `-v`), and cannot target or enclose any `zctr` config, cache, data
or runtime directory (`EngineStorageBindForbidden`; see
[Container filesystems](filesystems.md) for how `zctr cp` handles host
sources). Use `--userns=keep-id`
when the workload must read or write bind-mounted files as the caller's numeric
UID/GID, and `:ro` or `readonly` for read-only mounts. Destinations must be
absolute, symlink-free, distinct from exact duplicates (`OverlappingMounts`)
and distinct from reserved paths
(`/`, `/dev`, `/proc`, `/sys`, `/etc/resolv.conf`, `/etc/hosts`;
`/etc/hostname` is intentionally overridable, and `--privileged` skips its
generated `/etc/hostname` bind mount when the user mounts `/etc/hostname`
explicitly). Nested parent/child user mounts and `--tmpfs` entries (for example
`-v /var` with `-v ./data:/var/data`) are allowed and stably sorted
parent-before-child by destination length; a child mount beneath a `:ro` parent
requires the child mountpoint to exist, and a child mount beneath a writable
host bind mount can cause `crun` to create missing mountpoint directories inside
the host bind source. At most 128 combined mounts and `--tmpfs` entries are
allowed (`TooManyMounts`).

`volume rm NAME` deletes one unreferenced volume. `volume prune` deletes **all
unreferenced volumes**, including named ones. `rm [-f|--force] [-v|--volumes] CONTAINER [CONTAINER...]`
(also `-fv`/`-vf`, up to **128** targets per call) removes one or more
containers; when `-v`/`--volumes` is passed, unreferenced anonymous volumes
attached to each removed container are deleted as well.

## Resource limits

```sh
zctr run -d --name limited -m 256m --cpus 0.5 --pids-limit 128 \
  --ulimit nofile=1024:1024 alpine sleep 300
zctr stats --json limited
zctr top limited
zctr pause limited
zctr unpause limited
zctr rm -f limited
```

The supervisor creates a private cgroup v2 subtree in the delegated user
session and verifies requested limits before starting the container via
embedded `libcrun`. `--memory`
(`-m`) and `--memory-swap` round up to the host page size; `--memory-swap`
represents memory plus swap, requires `--memory`, disables swap when equal to
`--memory`, and accepts `-1` for unlimited swap. `--cpu-shares` (`2..262144`)
sets relative weight, and `--cpuset-cpus` / `--cpuset-mems` canonicalize CPU
and Non-Uniform Memory Access (NUMA) lists and require an exact match with
`cpuset.*.effective`.

`systemd` delegates `cpu memory pids` to user sessions by default; delegating
`cpuset` requires `Delegate=cpu cpuset io memory pids` on `user@.service` (see
[Install](install.md#systemd-cgroup-v2-cpuset-delegation)).
Without delegation, plain runs still work while limit, `pause`, `stats` and
`top` commands report the missing controller with exit status `125`. See
[Operations](operations.md#logs-and-resource-views) for `logs`, `top` and
`stats`.

## Identities and isolation

Container UID `0` maps to the calling host UID in both `single` (`0 <uid> 1`)
and `private` (`0 <uid> 1` plus `1 <subuid_start> <subuid_count>`) modes.
`--userns=auto` (the default for image runs) selects `private` when
`/etc/subuid` and `/etc/subgid` define ranges for the caller's `/etc/passwd`
login name (or numeric UID), `/usr/bin/newuidmap` and `/usr/bin/newgidmap`
are executable at those exact paths, and `NoNewPrivs` is unset; otherwise
`auto` falls back to `single` (failing with `UnmappedImageUser`,
`UserRequiresSubordinateIds` or `GroupsRequireSubordinateIds` if a non-root
user or `--group-add` is requested). `--userns=private` requires subordinate
mappings, and `--userns=keep-id` places the caller's numeric `UID:GID` inside
a nested OCI namespace when `UID < subuid_count` and `0 < GID < subgid_count`
(`InsufficientSubordinateIds` otherwise). Pass `-u` (`--user name[:group]`)
and repeatable `--group-add` to select container identities.

By default (without `--privileged`), processes run with `noNewPrivileges: true`.
`single` mode grants zero capabilities; mapped container root (`private`, or
`keep-id` with `-u 0`) receives `CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `FSETID`,
`KILL`, `SETGID`, `SETUID` and `NET_BIND_SERVICE`, adjustable with
`--cap-drop ALL` and `--cap-add NAME`. Under `--privileged`, all 41 Linux
capabilities (`CAP_CHOWN` through `CAP_CHECKPOINT_RESTORE`) and
`noNewPrivileges: false` apply inside the private user namespace. Every
non-`--privileged` container receives a read-only `/proc` with sensitive paths
masked (`/proc/kcore`, `/proc/keys`, `/sys/firmware`,
`/sys/devices/virtual/powercap`, etc.) and a fixed seccomp denylist blocking
mount, kernel module, keyring, tracing, BPF, `unshare`, `setns` and
`userfaultfd` syscalls unless explicitly relaxed by `--security-opt` or
`--privileged`. Because seccomp uses a denylist and container UID `0` maps to
the host caller, run trusted images and avoid exposing sensitive host paths.
`libcrun`'s ELF constructor `ensure_cloned_binary()` is disabled at compile
time in `build.zig` so non-container commands keep their real `/proc/self/exe`
(for `generate systemd` and `zctr-watch`). Instead, CVE-2019-5736 (host binary
overwrite) self-cloning runs explicitly via `libcrun.ensureCloned()` in
[internal helper entry points](cli.md#internal-helper-entry-points-unstable)
(`__runtime`, `__exec` and `__oci create`) before executing container code.

Container creation (`run`) allocates an isolated session keyring, whereas
`exec` sets `libcrun_context_set_no_new_keyring(ctx, true)` so repeated
`zctr exec` calls do not exhaust the per-user Linux kernel key quota
(`kernel.keys.maxkeys`, default `200`). Default containers still block keyring
syscalls (`add_key`, `keyctl`, `request_key`) via the fixed seccomp denylist;
when the container itself is created with `--privileged` or
`--security-opt seccomp=unconfined`, seccomp is disabled and `exec` inherits
access to the host caller's kernel session keyring (`exec --privileged` only
sets `noNewPrivileges: false` and full capabilities without disabling the
container's seccomp denylist).

For signature verification with `policy.json`, see
[Image distribution](images.md#signing-and-policyjson) (`policy.json` is
skipped on cached `--pull=missing` hits, `load` and `import`; use
`--pull=always` to re-verify against the registry).

Additional runtime flags on `run` and `create` (`--privileged` is also
accepted on `exec`):

- `--security-opt OPT`: accepts `seccomp=unconfined` (omits `linux.seccomp`),
  `no-new-privileges` (`=true` / `:true`; accepted as a compatibility no-op,
  does not override `--privileged`), `apparmor=unconfined` and
  `label=disable` (compatibility no-ops; `zctr` does not attach container
  AppArmor or SELinux labels).
- `--cgroupns private|host`: selects the cgroup namespace (`private` is the
  default under `--privileged`).
- `--sysctl KEY=VALUE` (up to **64** entries, `TooManySysctls`): sets namespaced
  kernel parameters matching `net.`, `fs.mqueue.`, `kernel.shm`, `kernel.sem` or
  `kernel.msg` prefixes.
- `--device PATH[:CONTAINER_PATH[:PERM]]` (up to **32** entries,
  `TooManyDevices`): bind-mounts safe character devices (`/dev/fuse`,
  `/dev/net/tun`, `/dev/null`, `/dev/zero`, `/dev/full`, `/dev/random`,
  `/dev/urandom`, `/dev/tty`). `:PERM` accepts only masks containing both `r`
  and `w` (e.g., `rw`, `wr`, `rwm`) and **fails closed** with
  `UnsupportedDevice` (exit `125`) on `:r`, `:rm`, `:w`, `:m`, duplicates or
  unknown characters, because Linux `may_open()` ignores `MS_RDONLY` on
  character device nodes (`S_ISCHR`) and unprivileged user namespaces cannot
  load cgroup v2 extended Berkeley Packet Filter (eBPF) device filters.
- `--init=false`: accepted as a compatibility no-op (`--init` and
  `--init=true` fail with exit status `125`). `zctr-watch` runs outside the
  container PID namespace and does **not** inject an in-container PID 1 init
  reaper.

## System containers, DinD and rootless `kind`

Docker-in-Docker (`DinD`) and Kubernetes-in-Docker (`kind`) rely on
`--privileged`, which remains **strictly rootless**: `zctr` still rejects host
`UID 0` and promotes `--userns=auto` to `private` (requiring `/etc/subuid` and
`/etc/subgid`; `--privileged` combined with `--userns=single` or
`--userns=keep-id` fails with `PrivilegedRequiresPrivateUserns`, exit status
`125`). `exec --privileged` likewise checks the target container's persisted
`userns` mode and rejects non-`private` containers with
`PrivilegedRequiresPrivateUserns`.

Within the private user namespace, `--privileged` changes these defaults:

- **Capabilities & seccomp:** all 41 Linux capabilities (`CAP_CHOWN`..`CAP_CHECKPOINT_RESTORE`), `noNewPrivileges: false`, and `linux.seccomp` omitted.
- **Paths & propagation:** `maskedPaths` and `readonlyPaths` cleared; `rootfsPropagation: "shared"` (shared root mount propagation; workloads like `dockerd`/`systemd` can call `mount --make-rshared /` inside the namespace).
- **Mounts:** `/proc` read-write, `/sys` (`sysfs`, read-only), `/sys/fs/cgroup` (`cgroup2`, read-write), `--cgroupns=private` by default, and host `/dev/fuse` and `/dev/net/tun` bind-mounted when present.
- **Private `/etc/*` files:** bundle-generated `/etc/resolv.conf`, `/etc/hosts` and `/etc/hostname` mount read-write unless `--read-only` is set (explicit bind mounts on `/etc/hostname` are preserved). Under `--privileged --network=host`, `zctr` copies host `/etc/resolv.conf` into the private bundle directory instead of bind-mounting the host file read-write.
- **Console persistence:** detached `--tty` runs keep the PTY slave open in `zctr-watch` until PID 1 exits so `systemd` containers can close and reopen `/dev/console` without losing logs.

For Docker CLI compatibility, `docker run` / `docker create` translates
`--userns=host` to `--userns=private` (see [CLI shim](cli.md#docker-cli-shim)).

Host prerequisites for nested engines and `kind`:

- Delegated cgroup v2 (`Delegate=cpu cpuset io memory pids` on
  `user@.service`; see [Install](install.md#systemd-cgroup-v2-cpuset-delegation)).
- Accessible `/dev/fuse`, `/dev/net/tun`, `subuid`/`subgid` ranges, and
  kernel netfilter NAT modules. `kind` (`v0.33.0` + `kindest/node:v1.37.0`) was
  verified with default `kube-proxy` `iptables` mode (`iptables-legacy` NAT on
  Linux 7.1.5); other `kube-proxy` modes or restricted kernels are untested.
- On Ubuntu 24.04+ with `kernel.apparmor_restrict_unprivileged_userns=1`,
  install the `.deb` package at `/usr/bin/zctr` so `/etc/apparmor.d/zctr`
  grants `userns` (see [Ubuntu AppArmor setup](install.md#ubuntu-apparmor-user-namespaces)).

```sh
# zctr-in-zctr (mount the static binary; --network=none cannot pull inside)
zctr run --rm --privileged --network=none \
  -v "$(command -v zctr):/usr/local/bin/zctr:ro" alpine:latest sh

# docker:27-dind over loopback TCP 2375 (plaintext; DOCKER_TLS_CERTDIR= disables TLS)
zctr docker run -d --privileged --name dind -e DOCKER_TLS_CERTDIR= \
  -p 127.0.0.1::2375 docker:27-dind
addr=$(zctr port dind 2375/tcp)
DOCKER_HOST="tcp://$addr" docker pull alpine:3.21
DOCKER_HOST="tcp://$addr" docker run --rm alpine:3.21 uname -s
zctr docker rm -fv dind

# docker:27-dind over loopback mTLS TCP 2376
mkdir -p "$PWD/certs"
zctr docker run -d --privileged --name dind-tls -e DOCKER_TLS_CERTDIR=/certs \
  -v "$PWD/certs:/certs" -p 127.0.0.1::2376 docker:27-dind
tls_addr=$(zctr port dind-tls 2376/tcp)
DOCKER_HOST="tcp://$tls_addr" DOCKER_TLS_VERIFY=1 \
  DOCKER_CERT_PATH="$PWD/certs/client" docker pull alpine:3.21
DOCKER_HOST="tcp://$tls_addr" DOCKER_TLS_VERIFY=1 \
  DOCKER_CERT_PATH="$PWD/certs/client" docker run --rm alpine:3.21 uname -s
zctr docker rm -fv dind-tls

# kind (installed separately; verified with v0.33.0) using a docker -> zctr symlink
mkdir -p ~/.local/share/zctr-kind-bin
ln -sf "$(command -v zctr)" ~/.local/share/zctr-kind-bin/docker
PATH="$HOME/.local/share/zctr-kind-bin:$PATH" \
  KIND_EXPERIMENTAL_PROVIDER=docker \
  kind create cluster --name zctr-kind --wait 180s
```

On Ubuntu 24.04 hosts shipping `passt 0.0~git20240220`, an upstream bug breaks
forwarded `docker0` → `pasta` TCP connections from nested containers (while
`dockerd` itself and `--network=host` remain unaffected). See the workaround in
[Troubleshooting](troubleshooting.md#network-and-resources).

### Known limits (DinD and `kind`)

- **Multi-node `kind` (`worker` + `haproxy`):** untested end-to-end. The
  named-network TUN switch drops packets outside `10.231.<prefix>.0/24` and
  `fd7a:6374:7200:<prefix>::/64`, so unencapsulated cross-node Pod routing
  (`kindnet`) requires an encapsulating Container Network Interface (CNI)
  plugin (VXLAN/Geneve overlay) or routed-subnet support.
- **Mount suffixes (`extraMounts`):** `-v` / `--mount` accepts `ro`, `rw` and
  `nocopy` (`volume-nocopy`); propagation (`:rshared`, `:rslave`, `:rprivate`)
  and SELinux relabel (`:z`, `:Z`) suffixes are unsupported.
- **`kind` provider:** use `KIND_EXPERIMENTAL_PROVIDER=docker` with a
  `docker -> zctr` symlink (`kind`'s `podman` provider rejects `0.x` versions
  because it requires `>= 1.8.0`).
- **Untested secondary flows:** `kind export logs`, `kind load image-archive`,
  `extraPortMappings`, `kube-proxy` `nftables` mode, nested `docker compose`
  inside `docker:dind`, and physical host reboot recovery.
- **DNS in `--privileged` user-network containers:** `--privileged` containers
  on user-defined networks use `127.0.0.11:53` for peer name resolution and
  mount `/etc/resolv.conf` read-write (unless `--read-only`), so in-container
  daemons (`systemd-resolved`, `kubelet`, `dockerd`) can overwrite
  `/etc/resolv.conf` or collide with `127.0.0.11:53`; `127.0.0.11` serves UDP
  `A`/`AAAA` queries only (no TCP or `SRV`).
- **`--init=true`:** rejected (`125`); `zctr` does not inject an in-container
  PID 1 reaper (`tini`/`docker-init`).

## Logs, image cache and tests

- **Detached logs and monitoring:** see [Operations](operations.md#logs-and-resource-views)
  and [History and storage](operations.md#history-and-storage).
- **Local image catalog and ceilings:** see
  [Image distribution](images.md#local-catalog-and-garbage-collection).
- **Test suites and conformance gates:** see the
  [Release checklist](release.md#build-and-test).
