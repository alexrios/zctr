# zctr

A daemonless, rootless Linux container engine in Zig. The CLI pulls public
images over HTTPS and runs foreground and detached containers with crun.
All commands reject UID 0. There is no privileged fallback.

## Run Alpine

Use a regular Linux account with unprivileged user namespaces, kernel
OverlayFS with `userxattr` support, system CA certificates, libarchive.so.13 and crun on PATH.
Images with deletions also need a cache filesystem with user extended
attributes and a kernel that recognizes OverlayFS whiteout attributes.
For layers with file whiteouts, zctr tests the kernel's behavior in the
private mount namespace before starting crun.
Tested on x86-64 with Linux 7.1.5, Zig 0.17.1 and crun 1.14.1. The Zig
version is pinned in `mise.toml`.

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/zctr run --rm docker.io/library/alpine:latest uname -a
./zig-out/bin/zctr run --pull=never alpine cat /etc/alpine-release
```

The first command that needs an uncached image downloads it. `alpine`
means `docker.io/library/alpine:latest`. Progress goes to stderr.
To update the tag and keep a reproducible reference, capture the output
of `pull` and reuse it offline.

```sh
image=$(./zig-out/bin/zctr pull alpine)
./zig-out/bin/zctr run --pull=never "$image" sh -ec '
  id
  cat /proc/self/uid_map /proc/self/gid_map
  grep -E "CapEff|NoNewPrivs" /proc/self/status
'
```

A single-ID mapping of `0 1000 1` maps container root to host ID 1000.
With configured subordinates, `--userns=auto` can also map additional IDs.
See the identity section below for prerequisites.

## Sessions and runtime options

```sh
zctr run --rm -it alpine sh
zctr run -dit --name console alpine sh
zctr attach console
zctr exec -it console sh
zctr exec -e MESSAGE=hello -w /tmp console sh -c 'echo "$MESSAGE"'
zctr rm -f console
```

Use Ctrl-P Ctrl-Q to leave an attached session. Attach replays retained
output before following it. A TTY merges both streams. The supervisor
keeps stdin open for detached `-i` sessions. Foreground runs retain the
original inherited stdin behavior. `exec` reads stdin with `-i` or `-t`.
CLI failures return 125. Foreground commands return the process exit status.

Put all engine options before the image or `--rootfs DIR`. Everything after
the image is an argument to the process. A command replaces image Cmd and
follows the image Entrypoint. `--entrypoint CMD` replaces both. An empty
entrypoint clears it. `-w` overrides WorkingDir. `--hostname` overrides zctr.

Environment values are applied from image Env, [configuration](cli.md#defaults),
each `--env-file` in order, then `-e` or `--env` in order. The last value for
a key wins. Files contain literal NAME=value lines. Blank lines and lines
starting with # are skipped.
A bare name takes the host value or removes the key if unset. Inspection
omits environment values. The private definition contains them in plaintext.

Use `--read-only` for an immutable root view and repeat `--tmpfs /path:size=8m,mode=1777,noexec`
for writable scratch space. A local `--rootfs DIR` is always read-only.
Provide its dev, proc and tmp mountpoints and a command.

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

Use a name, a full ID or a unique ID prefix of four or more characters.
Names start with an ASCII letter or digit and allow letters, digits, dots,
underscores and hyphens up to 63 characters. `start -a` runs attached.
`stop` uses `--stop-signal`, the image StopSignal or SIGTERM, in that order.
It escalates to SIGKILL after `--stop-timeout` seconds (default three).
`-t 0` skips the grace period. `rm -f` stops before removal. `wait` prints
the exit code. Inspect timestamps are Unix milliseconds.

Created, detached and named image containers keep definitions and writable
state in `$XDG_DATA_HOME/zctr/containers` (default `~/.local/share/zctr/containers`).
Unnamed foreground runs and foreground `--rootfs` runs retain the original
ephemeral behavior. `--rm` always selects ephemeral storage. The supervisor removes
detached `--rm` containers at exit. An existing waiter keeps the exit code.
Later commands reconcile interrupted cleanup. A lock on each persistent
container directory prevents simultaneous use across runtime directories.
Runtime bundles and logs live under `$XDG_RUNTIME_DIR/zctr/containers` or the
private fallback `/tmp/zctr-runtime-UID/containers`. An intact persistent
definition can restart after runtime storage is lost. The log files cannot
be recovered that way. Legacy runtime-only records can be stopped and removed.

## Networking

Image runs use pasta in a private namespace. `--network=none` keeps only
loopback and `--network=host` explicitly shares the host network. Local
rootfs runs default to none unless ports are requested. Automatic port
forwarding is disabled. The supervisor sets up networking before executing
the command and reaps pasta on exit. The image receives a read-only DNS
resolver file when connected. For IPv6 on the single-peer pasta link,
zctr configures [duplicate address detection](https://docs.kernel.org/networking/ip-sysctl.html)
inside the new namespace only and waits for tentative addresses to clear.
It leaves the host settings unchanged.

```sh
zctr run --rm alpine wget -qO- https://example.com
zctr run -d --name web -p 8080:80 nginx:alpine
zctr port web
zctr port web 80/tcp
zctr rm -f web
```

Use repeated `-p [ADDRESS:][HOST_PORT:]PORT[/tcp|udp]`. The default address
is 127.0.0.1. An empty or zero host port selects an ephemeral port. Specify
a non-loopback address only when external access is intended.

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

Use a private env file containing POSTGRES_PASSWORD for the database example.
A named volume is created on demand and persists until explicitly removed.
`-v /data` and unoverridden image Volumes allocate anonymous volumes.
`--rm` releases the container's unshared anonymous volumes. On first use,
zctr copies the image directory into the volume with mapped ownership.
Use `volume-nocopy` in a long mount or `:nocopy` in a short one to skip
the initial contents. The mountpoint in `volume inspect` is null until
initialization. Volume data lives under `$XDG_DATA_HOME/zctr/volumes`.

A bind source is an existing file or directory. Use an absolute path or
one starting with a dot in short syntax. Use `--userns=keep-id` for
host-owned files. The default mount is writable. Use `:ro` or `,readonly`
to prevent writes. Mount destinations must be absolute, free of symlink
components and distinct from reserved system paths. Overlapping user mounts
are rejected. The engine never removes a bind source.

`volume rm NAME` deletes the named volume and its contents.
`volume prune` deletes **all unreferenced volumes**, including named ones.
Both check created, running and stopped definitions under the lifecycle lock.

## Resource limits

```sh
zctr run -d --name limited --memory 256m --cpus 0.5 --pids-limit 128 \
  --ulimit nofile=1024:1024 alpine sleep 300
zctr stats --json limited
zctr top limited
zctr pause limited
zctr unpause limited
zctr rm -f limited
```

The supervisor creates a private cgroup v2 subtree in the delegated user
session. It sets and reads back requested limits before starting crun.
`--memory-swap` specifies memory plus swap and requires `--memory`.
Equal values disable swap. Use `-1` for unlimited swap.
`--cpu-shares` selects relative weight, `--cpuset-cpus` requests a CPU
list such as `0-1,4` and `--cpuset-mems` requests NUMA memory nodes.
Requested sets are canonicalized and must match `cpuset.cpus.effective`
and `cpuset.mems.effective` in the delegated subtree. Delegating `cpuset`
to unprivileged sessions requires `Delegate=cpu cpuset memory pids` on
the host's `user@.service`; the test machine delegates `cpu memory pids`.
Without delegation, plain runs remain available. Limits, freeze, stats
and top report missing prerequisites. `inspect` includes exit reason,
OOM state and requested limits. `stats` is a point-in-time sample.

## Identities and isolation

Image runs use the installed newuidmap and newgidmap helpers when the user
has subordinate ranges in /etc/subuid and /etc/subgid and the session
permits them. `--userns=private` requires them. `--userns=single` restricts
the mapping to root and the caller. `--userns=keep-id` uses a nested mapping
to keep the caller's numeric IDs inside the workload. Specify
`--user name[:group]` or numeric IDs and repeat `--group-add` for additional
memberships. Host configuration is never modified. Single-ID mode cannot
represent image owners other than root. Services that change identities,
including nginx and PostgreSQL, should use a mapped session.

All processes use no-new-privileges. The single-ID default has no effective
capabilities. Mapped root receives CHOWN, DAC_OVERRIDE, FOWNER, FSETID,
KILL, SETGID, SETUID and NET_BIND_SERVICE. Use `--cap-drop ALL` and
`--cap-add NAME` to select a smaller set. The default crun seccomp filter
rejects selected mount, tracing, keyring and kernel administration calls.
The process sees a read-only proc mount with sensitive paths masked.
This is a denylist. Use trusted images. Container root maps to an unprivileged
user and can still affect accessible host data. Avoid sharing sensitive paths.
The cache owner and host runtime are trusted. Image digests do not establish
publisher identity.

## Read detached container logs

```sh
id=$(./zig-out/bin/zctr run -d --name logger alpine sh -ec '
  echo started
  sleep 1
  echo finished >&2
')
./zig-out/bin/zctr logs -f logger
./zig-out/bin/zctr logs "$id"
./zig-out/bin/zctr rm "$id"
```

`logs` prints the retained bytes in order and exits. `-f` or `--follow`
replays that history, follows rotations and exits after the final write.
Ctrl+C stops the follower and leaves the container running. Applications
that buffer output need to flush it before it becomes visible.

Replay writes the combined stdout and stderr bytes to stdout in capture
order, without labels, timestamps or added newlines. crun diagnostics
stay separate.

Logs survive `stop` and natural exit until the container is removed.
Omit `--rm` to keep logs for later. A follower that already opened a log
can finish reading it after removal. Foreground runs and containers started
before log capture was added return `LogsUnavailable`.

### Select and format records

```sh
zctr logs --tail 50 --timestamps worker
zctr logs --since 15m --stream stderr --json worker
zctr logs --since 2026-01-01T00:00:00Z --until 2026-01-02T00:00:00Z worker
zctr logs --tail 0 -f worker
```

Time bounds accept UTC timestamps ending in Z, Unix seconds including
fractions, or a duration before now using ms, s, m, h or d. The lower
bound is inclusive and the upper bound exclusive. A follower stops at
the upper bound. Tail counts lines in the selected output, including
a final line without a newline.

The local driver captures stdout and stderr separately. A PTY has a
single tty stream. JSON Lines records include UTC time, stream, encoding,
log and a partial flag. The timestamp marks the capture, so one read can
share its time across several lines. A partial line can continue in the
next record. Non-UTF-8 bytes use base64 in JSON. Raw output remains binary.
Use `--log-driver=none` on a detached noninteractive run to discard output.

### Limit disk usage

Each new detached container keeps up to **30 MiB of output** by default,
across three 10 MiB files in its private runtime bundle. This budget
applies to the combined streams of one container. Allow additional space
for filesystem overhead, runtime metadata and other containers.

```sh
id=$(./zig-out/bin/zctr run -d --log-max-size=1MiB --log-max-files=2 \
  alpine sh -ec 'yes sample | head -c 5000000')
./zig-out/bin/zctr logs -f "$id" >/dev/null
./zig-out/bin/zctr logs "$id" | wc -c
./zig-out/bin/zctr rm "$id"
```

Sizes are positive whole bytes or use a binary suffix such as `64k`,
`1MiB` or `1g`. The file count includes the active file. When a full
file receives another byte, the writer moves to the next file, clearing
the oldest one if all files have been used. With one file, the next byte
starts a fresh log. Rotation can split lines. In the example, replay
returns the last full file plus the partial one, or 1,854,272 bytes.

A separate circular index uses eight header bytes plus 32 bytes per
capture, capped at the smaller of 65,536 captures and the retention budget
in bytes. Unindexed bytes remain readable as combined output. A structured
reader reports missing metadata and time filters skip undated bytes.

The files are reused in place so even a stalled reader cannot keep extra
generations on disk. Use `logs` to read them in order. If rotation overtakes
a reader, it reports the number of skipped bytes on stderr and resumes at
the oldest retained byte. If storage fails, the helper drains and discards
further writes so the workload can continue. `logs` reports `LogWriteFailed`.

Containers started with the earlier single-file logger remain readable.
Recreate those containers to enable rotation.

## Manage local images

These commands operate on the current user's cache without contacting a
registry. This example removes the Alpine tag, previews the space that
can be reclaimed and collects unused data.

```sh
./zig-out/bin/zctr images
./zig-out/bin/zctr rmi alpine:latest
./zig-out/bin/zctr gc --dry-run
./zig-out/bin/zctr gc
```

`images` lists each local reference with its full digest, layer count and
stored layer bytes. Two rows can count the same shared bytes. Use the GC
preview to estimate what can actually be removed.

`rmi` removes one reference. Supply its name, a full `repository@sha256:…`
pin or a full `sha256:…` digest that matches exactly one row. Tags and pins
are independent. For example, running a digest returned by `pull alpine`
records a separate pin. Removing the tag keeps that pin usable offline.

`gc` keeps every image referenced by a tag, pin or retained container.
It follows the selected platform manifest, config, stored blobs and unpacked
layer digests. A shared layer is collected only after its last user is gone.
If a container still uses a removed image, run `gc` again after removing the container.
The preview lists candidates. Both modes report logical file bytes, which
can differ from the change in free disk space. The `active` count is the
number of distinct images held by running containers. The `partials` and
`metadata` counts include interrupted transfers, abandoned staging
directories and obsolete cache bookkeeping files.

Pulls and startup hold a shared cache lock. Removal and GC wait for those
operations. Each container holds a lease for its image, so unrelated
images can be collected during a run. If the supervisor dies while its workload
survives, GC checks the saved runtime state before releasing the image.
If the cache is busy or a different cache is selected during container
removal, the next GC can reclaim the expired lease as metadata. A damaged
reference or unreadable manifest stops collection before deletion.
Interrupted layer removal leaves a staging directory for the next collection.

**Upgrading an older cache.** Old tags appear as `ref@<hash>` until their
next successful resolution. Either the original name or that exact key
works with `rmi`. Older digest-only downloads have no reference record.
Before the first collection, finish runs started by older binaries and use
`zctr pull repository@sha256:…` to retain any such images.

## Writable image runs

Each image container has its own [OverlayFS](https://docs.kernel.org/filesystems/overlayfs.html)
view. Shared layers are bound read-only. Retained writes use upper and work
directories on persistent storage. Temporary runs use tmpfs. The host
sees neither the private mounts nor the container root as a global mount.

A fresh zctr process sets up the user and mount namespaces, maps the calling
user, makes mount propagation private and mounts the overlay. It then becomes
crun. The parent stays in the host namespaces. For detached runs, crun
exits after startup and the Linux child subreaper `zctr-watch` adopts the
workload, handles its logs and records its exit status. With `--network=none`
or `--network=host`, this leaves one resident supervisor per container.
The default pasta network also needs its own networking process.
The kernel releases the mounts
when the namespaces go away. A failed namespace or mount operation stops
startup with exit status 125.

## Images and cache

The native Zig client implements [OCI distribution](https://github.com/opencontainers/distribution-spec/blob/main/spec.md)
pulls, pushes and [bearer authentication](https://docs.docker.com/reference/api/registry/auth/).
See [image distribution](images.md) for login, policy and archive formats.
It accepts tags and SHA-256 digests, selects a native Linux image from
OCI indexes or Docker manifest lists, and supports OCI and Docker schema 2
manifests. Use a hostname and optional port for another HTTPS registry.

The per-user cache lives in `$XDG_CACHE_HOME/zctr` or `~/.cache/zctr`.
`pull` stores SHA-256 blobs and local references. It checks descriptor sizes
and digests before publishing a reference. The first `run` unpacks each missing
layer into `layers/v1/<hex DiffID>/rootfs`. The [DiffID](https://github.com/opencontainers/image-spec/blob/main/config.md#layer-diffid)
is the SHA-256 digest of the uncompressed tar. Images with the same layer
share a single directory, even if the layer was compressed differently.

One writer at a time verifies and extracts a given layer in a staging
directory. It converts [OCI whiteouts](https://github.com/opencontainers/image-spec/blob/main/layer.md#whiteouts)
to OverlayFS metadata and publishes the complete directory by atomic rename.
Later runs recheck blob digests and unpacked file metadata without decompressing
or extracting known layers. A new blob encoding is decoded once to verify
its DiffID before reusing the directory.

Keep the cache private. Metadata checks catch ordinary edits but cannot
protect against the cache owner changing the verification records. If
`InvalidLayerCache` appears, stop runs using the cache and remove the affected
layer directory or the entire `layers/v1` directory. The next run rebuilds
missing layers from the cached blobs, including with `--pull=never`.

Plain, gzip and zstd tar layers are supported. Limits per image are 128
layers, 512 MiB of stored layer data and 1 GiB of uncompressed tar data.
Allow space on the cache filesystem for the shared directories and one
temporary uncompressed tar per writer for compressed layers. Plain layers use
the existing blob directly. Cached layers have no automatic eviction.

The extractor supports files, directories, symlinks and hard links to
earlier regular files in the same layer. It restores user attributes on
files and directories except the reserved `user.overlay.*` namespace.
Device entries are rejected. Setuid and setgid bits are stripped.
See the [compatibility matrix](../ROADMAP.md) for remaining work.

## Tests

```sh
mise run test
mise run test-alpine
mise run test-workloads
```

The offline suite uses Bash, static BusyBox, util-linux unshare and Python 3.9+
with its standard library. Having the zstd CLI installed enables the zstd
fixture. The offline suite races first runs, checks whiteouts and private
writes, and collects unused data while a container is running. It covers
shared layers, alternate encodings, damaged metadata, older references
and dry-run accuracy. Lifecycle tests cover concurrent name reservations,
failed starts, graceful and forced stops, PID mismatches, runtime crashes
and cleanup. Log tests cover size boundaries, binary data, simultaneous
followers, slow and interrupted readers, removal and name reuse. The live
test pulls Alpine into a temporary cache and checks rootless mappings,
private writes, blob hashes, shared inodes, log rotation and image
collection while a detached container is running.


The opt-in workload suite pulls six public images into disposable XDG
directories. It requires an ordinary user session with working subordinate
ID helpers, pasta, CPU, memory and pids controllers. It uses synthetic
database credentials and ephemeral IPv4 loopback ports. It checks Redis,
nginx, PostgreSQL persistence and a memory-limited OOM in its own cgroup.
