# Building an image

`zctr build -t|--tag IMAGE [-f|--file FILE] [--format oci|docker] [--platform PLATFORM] [--build-arg NAME[=VALUE]] [--secret SPEC] [--ssh SPEC] [--cache-from SPEC] [--cache-to SPEC] [--target STAGE] [--no-cache] [--pull[=missing|always|never]] [--network pasta|none] [-q|--quiet] CONTEXT`
reads `Containerfile` or `Dockerfile` from a local context directory.
Build trusted recipes and review the files sent to `COPY`.

```Dockerfile
FROM alpine AS render
ARG TITLE=hello
WORKDIR /work
RUN echo "$TITLE" > index.html

FROM nginx:alpine
COPY --from=render /work/index.html /usr/share/nginx/html/
EXPOSE 80
HEALTHCHECK --interval=5s CMD wget -qO- http://127.0.0.1/ >/dev/null
```

```sh
zctr build -t local/web --network=none --build-arg TITLE=example .
zctr run -d --name demo -p 127.0.0.1::80 local/web
zctr port demo 80
zctr rm -f demo
```

`-p 127.0.0.1::80` publishes container port 80 on an ephemeral host loopback
port (`zctr port demo 80` prints the assigned address). Passing a bare
`--build-arg NAME` without `=VALUE` reads `NAME` from the caller's host
environment (`BuildArgNotSet` if unset).

The builder implements a subset of the
[Dockerfile syntax](https://docs.docker.com/reference/dockerfile/) (up to 64
`FROM` stages per recipe).

| Instruction | Supported behavior |
| --- | --- |
| FROM | Image, `scratch` or previous stage, with optional `--platform=PLATFORM`. `AS` names the stage. |
| RUN | Shell or JSON argv, plus BuildKit-style `--network=none\|default\|host` and `--mount=type=cache\|secret\|ssh\|tmpfs\|bind` (up to 32 mounts per step). Executed in a disposable rootless container via embedded `libcrun` on the native platform. |
| COPY | Local paths, final-component globs, directory contents, JSON paths, `--link` (independent rebaseable layer cached across base-image changes) and `--from=STAGE_OR_IMAGE` by stage name, number or image reference. Numeric `--chown` and octal `--chmod`. Use a trailing slash to create a new directory. Existing directories and links are resolved inside the image with Linux openat2. Dangling destination links are rejected. |
| ADD | Local non-archive files and directories only (`--chown`, `--chmod` and `--link` supported). Remote URLs fail, and sources ending in `.tar`, `.tgz`, `.tar.gz`, `.tar.xz`, `.tar.bz2` or `.tar.zst` are rejected with `AddArchiveUnsupported` — use `COPY` to copy archive files without extraction. |
| WORKDIR, USER | Absolute or relative working directory, named or numeric user. |
| ENV, ARG, LABEL | Quoted words, assignments, variable expansion and build-only arguments. Declare an ARG again inside the stage to use a pre-FROM argument or predefined `TARGETPLATFORM`, `TARGETOS`, `TARGETARCH`, `TARGETVARIANT`, `BUILDPLATFORM`, `BUILDOS` and `BUILDARCH`. |
| CMD, ENTRYPOINT, SHELL | Shell or JSON command forms. SHELL takes a JSON array. |
| EXPOSE, VOLUME | Port metadata for TCP or UDP and volume paths. Publish ports explicitly at run time. |
| STOPSIGNAL, HEALTHCHECK | Stop signal, exec or shell probes with timing and retries, or NONE. |

Use `--target STAGE` to stop after a stage and `--platform PLATFORM` to
select a target platform for `FROM` and `ARG` defaults. Stages execute
in order. `--pull` (`--pull=always`) refreshes base and `COPY --from`
images, and `--pull=never` requires cached images; uncached or `--pull`
registry fetches evaluate [policy.json](images.md#signing-and-policyjson)
before downloading layers. Built layers and images follow the
[image size and layer ceilings](images.md#local-catalog-and-garbage-collection)
(`128` layers, `2 GiB` compressed, `4 GiB` uncompressed); tar packing for
individual built step layers is capped at `1 GiB`. Cross-platform `RUN`
execution and heredocs are unsupported. A normal
runtime mounts tmpfs on `/tmp`; build steps keep `/tmp` in the stage
filesystem so later `COPY --from` steps can read files written there.

## BuildKit-style mounts, secrets, SSH and registry cache

`RUN` accepts `--network=none|default|host` (`default` resets to the build-level
`--network` flag, `pasta` unless `--network=none` was passed) and up to 32
`--mount=...` flags:

| Mount type | Options and behavior |
| --- | --- |
| `cache` | `target=PATH`, `id=ID` (defaults to `target`), `sharing=shared\|private\|locked` (default `shared`), `ro\|rw`. Persisted under `$XDG_CACHE_HOME/zctr/build-mounts/<hex-sha256>` (falling back to `$HOME/.cache/zctr`) with `flock` locking (`shared` / exclusive `locked`) or disposable private dirs (`private`). Reported by text `builder du` (`build-mounts`) and removed by `builder prune`. |
| `secret` | `id=ID`, `target=PATH`, `required=true\|false`, `uid=N`, `gid=N`, `mode=OCTAL` (default `0400`). Supplied via `--secret id=ID,src=FILE` (`source=FILE` alias) or `--secret id=ID,env=VAR`. Staged inside the private `0700` bundle dir for that `RUN` only, zeroed and deleted on exit, never written to container `definition.json`, `build-v1` records or image layers. Secret rotation invalidates cache via an unsalted domain-separated SHA-256 digest (`secret\x00<id>\x00<bytes>`). |
| `ssh` | `id=ID` (default `default`), `target=PATH` (default `/run/buildkit/ssh_agent.0`), `required=true\|false`. Supplied via `--ssh ID[=SOCKET]` (defaults to `$SSH_AUTH_SOCK`). Verified to be a Unix domain socket, bind-mounted directly without changing host permissions, and exported via `SSH_AUTH_SOCK` inside `RUN`. |
| `tmpfs` | `target=PATH`, `size=SIZE` (default `64m`), `mode=OCTAL` (default `0755`). Ephemeral per-step `tmpfs` (`nosuid,nodev`). |
| `bind` | `target=PATH`, `source=PATH` (defaults to `.` for context or `/` for `from=`), optional `from=STAGE_OR_IMAGE`, `ro\|rw` (default `ro`). Omitting `from=` binds from the build context, rejecting `..` traversal and symlinks escaping the context (`UnsafeBuildBindSource`). Writable context binds (`rw`) run against a disposable copy so the host build context is never mutated. Content digest invalidates cache. |

Empty mount stubs created in the upper layer for `RUN --mount` targets are
stripped before archiving the step layer.

`COPY --link` and `ADD --link` cache an independent single-layer image
(`copy-link-v1`) keyed without the parent manifest digest so changing the
base stage rebases the cached layer directly without re-running `--from`.

Remote registry build cache uses `--cache-from [type=registry,ref=]REF`
(repeatable) and `--cache-to [type=registry,ref=]REF[,mode=min|max]`:

- `mode=min` (default) pushes cache records only for the final target stage.
- `mode=max` pushes records for every executed stage, including intermediate stages.
- On a cold store, `--cache-from` pulls missing layer blobs on demand, verifies digests and prints `CACHED (registry)` on hits.

## Context and cache

The context filter supports ordered `.dockerignore` rules, comments,
component wildcards, recursive `**` and `!` exceptions. The recipe,
ignore file, Git metadata and zctr storage are excluded. Source traversal
through symlinks and parent paths is rejected. Check the context for
sensitive files. Build arguments are visible to build commands and are
unsuitable for secrets.

`builder ls [--json]` and `builder du [--json]` show cached steps stored in
`$XDG_CACHE_HOME/zctr/build-v1` and the compressed size of each step's layer
(which can overlap across shared blobs); text `builder du` also reports
persistent `build-mounts` cache usage (omitted in `--json` output). `zctr gc`
and `zctr system prune` retain all `build-v1` records; run
`builder prune [-f|--force] [--json]` to delete cached build records and
persistent `build-mounts` directories (text output reports both counts;
`--json` lists removed `build-v1` keys), then garbage-collect unreferenced
build objects while keeping tagged images, pins and container leases intact.
`--no-cache` forces a rebuild and updates cache entries.

Each step's cache key hashes the parent manifest digest, target `platform`
(`os`, `architecture`, `variant`), instruction opcode and arguments, stage
`ARG` map, resolved `--network` mode (`pasta`, `none` or `host`), whether
`CMD` is still inherited from the base stage (`inherited_cmd`), and inputs:
selected local file digests (for `COPY`/`ADD`), `--from` manifest digest and
copy plan, or `RUN --mount` hashes (`secret` domain-separated digest,
`bind from=` manifest+subpath hash, or context `bind` archive digest).
`COPY --link` and `ADD --link` also maintain a separate `copy-link-v1` key
that omits the parent manifest digest, `ARG`, `--network` and `inherited_cmd`.
A cache hit skips executing the step, though `COPY`, `ADD` and context
`RUN --mount=type=bind` still hash local inputs. Layers use sorted paths and
normalized timestamps. Reproducible output requires pinned inputs and
deterministic commands; wall clock, network responses and package indexes can
still affect `RUN` output.

## Scripted working containers and Buildah parity

Reference version: **Buildah 1.33.7** (`image-spec 1.1.0-rc.5`, `runtime-spec 1.1.0`).

In addition to `Containerfile` builds (`--format oci|docker`), `zctr`
supports scripted working-container builds mapped to Buildah workflows (see
[Filesystem commands](filesystems.md) for `mount`/`commit` lock semantics and
[Multi-platform manifests](images.md#multi-platform-manifests) for index
commands):

| Buildah 1.33.7 workflow | `zctr` equivalent |
| --- | --- |
| `buildah bud [--format oci\|docker] [--platform P]` | `zctr build [--format oci\|docker] [--platform P]` |
| `buildah from [scratch\|IMAGE]` | `zctr from` (or `zctr builder from`) `[--name N] [--pull[=missing\|always\|never]] [--platform P] [--userns auto\|single\|private\|keep-id] IMAGE\|scratch` |
| `buildah mount` / `buildah umount` | `zctr mount [--timeout SECONDS] CONTAINER` / `zctr unmount CONTAINER` (`umount`) |
| `buildah copy` / `buildah add` | `zctr builder copy [--chown UID[:GID]] [--chmod MODE] [--from IMAGE] CONTAINER SRC... DEST` / `zctr builder add [--chown UID[:GID]] [--chmod MODE] CONTAINER SRC... DEST` |
| `buildah run` | `zctr builder run [--network pasta\|none\|host] [-u\|--user U] [-w\|--workingdir DIR] [-e\|--env K=V] CONTAINER [--] CMD...` |
| `buildah config` | `zctr builder config [OPTIONS] CONTAINER` (full option list below) |
| `buildah commit [--format oci\|docker] [--squash] [--rm]` | `zctr commit [-f\|--format oci\|docker] [--squash] [--rm] [--author A] CONTAINER [IMAGE]` |
| `buildah push ... oci: / docker-archive: / docker://` | `zctr save [-o PATH] [--format oci\|oci-dir\|docker]`, `zctr copy`, and `zctr push [--format oci\|docker]` |
| `buildah manifest create / add / remove / inspect / push` | `zctr manifest create`, `add [--os linux] [--arch A] [--variant V]`, `remove` (`rm`), `inspect [--remote] [--json]`, `push [--format oci\|docker] [--json] LIST [DEST]` |

`zctr builder config` updates staged OCI metadata on a stopped working
container for the next `commit`:

- `-e|--env K=V` or `K-` (unset), and `-l|--label K=V` or `K-` (unset).
- `-p|--port PORT[/tcp|udp]` or `PORT-`, and `-v|--volume PATH` or `PATH-`.
- `-w|--workingdir DIR`, `-u|--user USER[:GROUP]`, and `--stop-signal SIGNAL`.
- `--entrypoint CMD|JSON|""|"[]"`, `--cmd CMD|JSON|""|"[]"`, and `--shell '["/bin/sh","-c"]'` (setting or clearing `--entrypoint` clears `--cmd` unless `--cmd` is also passed).
- `--os linux`, `--arch ARCH`, `--variant VARIANT`, `--author NAME`, and `--created-by TEXT`.
- `--healthcheck NONE|CMD ...|CMD-SHELL ...`, `--healthcheck-interval TIME`, `--healthcheck-timeout TIME`, `--healthcheck-start-period TIME`, `--healthcheck-start-interval TIME`, and `--healthcheck-retries N`.

`builder run` defaults to `pasta` networking and also accepts `--network=none`
or `--network=host` (sharing the caller's host network namespace for that step).
`builder add` enforces the same local-only and `AddArchiveUnsupported` rules as
`ADD`, and host sources inside engine XDG directories are rejected with
`EngineStorageBindForbidden`.

```sh
cid=$(zctr from --name app-work scratch)
root=$(zctr mount "$cid")
mkdir -p "$root/etc" && echo "custom" > "$root/etc/app.conf"
zctr umount "$cid"
zctr builder copy --chmod 755 "$cid" ./busybox /bin/busybox
zctr builder run --network=none "$cid" /bin/busybox sh -ec 'echo ok > /ready'
zctr builder config --env MODE=prod --workingdir / --cmd '["/bin/busybox","cat","/ready"]' "$cid"
zctr commit --format oci --squash --rm "$cid" local/app:amd64
```

Limits relative to Buildah: cross-architecture `RUN` (which requires host
kernel `binfmt_misc` registration; `FROM --platform`, `COPY --link` and
`manifest` work natively without emulation), remote HTTP/Git `ADD` URLs and
automatic tar unpacking in `ADD` are intentionally unsupported. Newly auto-created parent directories in
`COPY --chown` remain root-owned (`0:0`), matching BuildKit/Dockerfile
behavior unless created beforehand. `RUN --mount` flags are currently
supported in `zctr build` (`Containerfile`/`Dockerfile`), not `zctr builder run`.
