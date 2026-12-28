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

A mapping of `0 1000 1` means container ID 0 maps to host ID 1000 for
one ID. The host IDs depend on the caller. The process runs with no
effective capabilities and with `noNewPrivileges` enabled.

## Commands

```text
zctr pull IMAGE
zctr images
zctr rmi IMAGE
zctr gc [--dry-run]
zctr run [-d|--detach] [LOG OPTIONS] [--name NAME] [--rm] [--pull=missing|always|never] IMAGE [COMMAND [ARG...]]
zctr run [-d|--detach] [LOG OPTIONS] [--name NAME] [--rm] --rootfs DIR COMMAND [ARG...]
zctr ps [-a|--all]
zctr logs [-f|--follow] CONTAINER
zctr stop [-t|--time SECONDS] CONTAINER
zctr rm [-f|--force] CONTAINER

LOG OPTIONS (detached only)
  --log-max-size SIZE    Maximum bytes per file (default 10MiB)
  --log-max-files COUNT  Files including the active one (1-32, default 3)
```

- `missing` uses the cached tag and fetches missing objects. This is the default.
- `always` refreshes tags and reuses verified blobs. An explicit `pull`
  also repairs corrupt blobs. `never` forbids registry access.
- A command replaces the image's `Cmd` and follows its `Entrypoint`.
  The image supplies `Env` and `WorkingDir`. Foreground runs inherit the
  standard streams without a pseudo-terminal, return crun's exit status
  and remove the container on exit. CLI errors return 125.
- `--rootfs` mounts a dedicated local directory read-only without OverlayFS.
  Supply the `dev`, `proc` and `tmp` mount points and an explicit command.

## Manage containers

```sh
id=$(./zig-out/bin/zctr run -d --name worker alpine sleep 300)
./zig-out/bin/zctr ps
./zig-out/bin/zctr stop -t 1 worker
./zig-out/bin/zctr ps -a
./zig-out/bin/zctr rm "$id"
```

`run -d` starts the workload in a separate session, prints the container
ID and exits. The workload reads from `/dev/null` and writes stdout and
stderr to a shared pipe. Each detached container has one unprivileged crun
process and a `zctr-log` helper. The helper reads only that pipe, rotates
files even with no readers and exits when the pipe closes. There is no
shared service or control socket.

- `ps` shows starting and running containers, including foreground runs.
  `ps -a` also shows retained exited containers. The PID is the host PID
  of the container's initial process.
- `stop` sends SIGTERM, waits up to three seconds by default, then sends
  SIGKILL if necessary. `-t 0` skips straight to SIGKILL. Stopping an
  already exited container succeeds. Signals use Linux pidfds after
  checking the container ID, bundle and PID against crun's state.
- `rm` removes a stopped container and frees its name. `rm -f` kills a
  running container first. Both leave the cached image and any local
  `--rootfs` directory intact.

Use a name, the full ID or a unique ID prefix of at least four characters.
Names are case-sensitive, start with an ASCII letter or digit and allow
letters, digits, dots, underscores and hyphens up to 63 characters.

Detached containers keep their records until `rm`. With `run -d --rm`,
`stop` removes the record and a natural exit is cleaned up by the next
`run`, `ps`, `logs`, `stop` or `rm`. In both cases private filesystem changes
disappear when the workload exits. Records and OCI bundles live in
`$XDG_RUNTIME_DIR/zctr/containers`. If `XDG_RUNTIME_DIR` is unset or
relative, zctr uses `/tmp/zctr-runtime-<uid>/containers`. Use the same
runtime directory across shells. These records are temporary and can
disappear at logout or reboot.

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

Replay writes the combined stdout and stderr bytes to stdout in pipe
order, without labels, timestamps or added newlines. crun diagnostics
stay separate.

Logs survive `stop` and natural exit until the container is removed.
Omit `--rm` to keep logs for later. A follower that already opened a log
can finish reading it after removal. Foreground runs and containers started
before log capture was added return `LogsUnavailable`.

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

`gc` keeps every image referenced by a tag, pin or running container.
It follows the selected platform manifest, config, stored blobs and unpacked
layer digests. A shared layer is collected only after its last user is gone.
If a container still uses a removed image, run `gc` again after it exits.
The preview lists candidates. Both modes report logical file bytes, which
can differ from the change in free disk space. The `active` count is the
number of distinct images held by running containers. The `partials` and
`metadata` counts include interrupted transfers, abandoned staging
directories and obsolete cache bookkeeping files.

Pulls and startup hold a shared cache lock. Removal and GC wait for those
operations. Each container holds a lease for its image, so unrelated
images can be collected during a run. If crun dies while its workload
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

Each image run gets a fresh [OverlayFS](https://docs.kernel.org/filesystems/overlayfs.html)
root. Writes, deletions and permission changes last for that run only.
For example, the second command prints the original Alpine release.

```sh
./zig-out/bin/zctr run --rm alpine sh -ec '
  echo modified >/etc/alpine-release
  cat /etc/alpine-release
  echo hello >/created
'
./zig-out/bin/zctr run --pull=never alpine sh -ec '
  test ! -e /created
  cat /etc/alpine-release
'
```

Each run bind-mounts the shared image layers read-only, newest first.
The kernel copies changed files into a private upper directory and records
deletions there. The upper and work directories share a fresh tmpfs, so
writes consume memory and potentially swap.

A fresh zctr process sets up the user and mount namespaces, maps the calling
user, makes mount propagation private and mounts the overlay. It then becomes
crun. The parent stays in the host namespaces. The kernel releases the mounts
when the namespaces go away. A failed namespace or mount operation stops
startup with exit status 125.

## Images and cache

The native Zig client implements public [OCI distribution](https://github.com/opencontainers/distribution-spec/blob/main/spec.md)
pulls and [anonymous bearer authentication](https://docs.docker.com/reference/api/registry/auth/).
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
temporary uncompressed tar per writer. Cached layers have no automatic eviction.

## Current limits

Use trusted images only. Digest checks establish content integrity. The
engine does not verify publisher signatures or apply a seccomp profile.

- Image files belong to the calling user. The engine maps only the caller's
  UID and primary GID and rejects images requesting a non-root user.
  Supplementary groups can appear as unmapped IDs.
- The extractor supports files, directories, symlinks and hard links to
  earlier regular files in the same layer. It restores user attributes on
  files and directories except the reserved `user.overlay.*` namespace.
  Device entries are rejected. Setuid and setgid bits are stripped.
- `/tmp` and `/dev` are separate private tmpfs mounts. The container
  has a private network namespace with no external connectivity.
  Registry downloads use the host network before startup.
- No registry login, persistent writable layers or resource limits.
- Detached containers have no reattachment, restart or exit code history.

## Tests

```sh
zig build test
zig build test-alpine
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
