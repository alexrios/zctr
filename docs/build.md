# Building an image

`zctr build -t|--tag IMAGE [-f|--file FILE] [--format oci|docker] [--platform PLATFORM] [--build-arg NAME[=VALUE]] [--target STAGE] [--no-cache] [--pull[=missing|always|never]] [--network pasta|none] [-q|--quiet] CONTEXT`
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
| RUN | Shell or JSON argv. Embedded `libcrun` executes the command in a disposable rootless container with pasta or `--network=none` on the native platform. |
| COPY | Local paths, final-component globs, directory contents, JSON paths and `--from=STAGE_OR_IMAGE` by stage name, number or image reference. Numeric `--chown` and octal `--chmod`. Use a trailing slash to create a new directory. Existing directories and links are resolved inside the image with Linux openat2. Dangling destination links are rejected. |
| ADD | Local non-archive files and directories only (`--chown` and `--chmod` supported). Remote URLs fail, and sources ending in `.tar`, `.tgz`, `.tar.gz`, `.tar.xz`, `.tar.bz2` or `.tar.zst` are rejected with `AddArchiveUnsupported` — use `COPY` to copy archive files without extraction. |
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
before downloading layers. Built layers and images are subject to the same
[image size and layer ceilings](images.md#local-catalog-and-garbage-collection)
(`128` layers, `512 MiB` compressed layer data, `1 GiB` uncompressed tar
data). Cross-platform `RUN` execution, BuildKit mounts, secrets and heredocs
are unsupported. A normal runtime mounts tmpfs on `/tmp`; build steps keep
`/tmp` in the stage filesystem so later `COPY --from` steps can read files
written there.

## Context and cache

The context filter supports ordered `.dockerignore` rules, comments,
component wildcards, recursive `**` and `!` exceptions. The recipe,
ignore file, Git metadata and zctr storage are excluded. Source traversal
through symlinks and parent paths is rejected. Check the context for
sensitive files. Build arguments are visible to build commands and are
unsuitable for secrets.

`builder ls [--json]` and `builder du [--json]` show cached steps in
`build-v1` and the compressed size of each step's layer (which can overlap
across shared blobs). `zctr gc` and `zctr system prune` retain all `build-v1`
records; run `builder prune [-f|--force] [--json]` to delete cached build
records and garbage-collect unreferenced build objects while keeping tagged
images, pins and container leases intact. `--no-cache` forces a rebuild and
updates cache entries.

Each step's cache key hashes the parent manifest digest, target `platform`
(`os`, `architecture`, `variant`), instruction opcode and arguments, stage
`ARG` map, `--network` mode (`pasta` or `none`), whether `CMD` is still
inherited from the base stage (`inherited_cmd`), and the content digest of
selected local files (or `--from` manifest digest and copy plan). A cache hit
skips executing the step, though `COPY` and `ADD` still hash local inputs.
Layers use sorted paths and normalized timestamps. Reproducible output
requires pinned inputs and deterministic commands; wall clock, network
responses and package indexes can still affect `RUN` output.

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

Limits relative to Buildah: cross-architecture `RUN` via user-mode QEMU,
remote HTTP/Git `ADD` URLs, automatic tar unpacking in `ADD` and BuildKit
`RUN --mount` secrets/caches are intentionally unsupported. Newly
auto-created parent directories in `COPY --chown` remain root-owned
(`0:0`), matching BuildKit/Dockerfile behavior unless created beforehand.
