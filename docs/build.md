# Building an image

`zctr build -t IMAGE CONTEXT` reads `Containerfile` or `Dockerfile`.
Use `-f FILE` to select another recipe. The context must be a local
directory. Build trusted recipes and review the files sent to COPY.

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

The builder implements a subset of the
[Dockerfile syntax](https://docs.docker.com/reference/dockerfile/).

| Instruction | Supported behavior |
| --- | --- |
| FROM | Image, `scratch` or previous stage, with optional `--platform=PLATFORM`. `AS` names the stage. |
| RUN | Shell or JSON argv. crun executes the command in a disposable rootless container with pasta or `--network=none` on the native platform. |
| COPY | Local paths, final-component globs, directory contents, JSON paths and `--from=STAGE_OR_IMAGE` by stage name, number or image reference. Numeric `--chown` and octal `--chmod`. Use a trailing slash to create a new directory. Existing directories and links are resolved inside the image with Linux openat2. Dangling destination links are rejected. |
| ADD | Local files and directories. Remote sources and automatic archive unpacking are unsupported. |
| WORKDIR, USER | Absolute or relative working directory, named or numeric user. |
| ENV, ARG, LABEL | Quoted words, assignments, variable expansion and build-only arguments. Declare an ARG again inside the stage to use a pre-FROM argument or predefined `TARGETPLATFORM`, `TARGETOS`, `TARGETARCH`, `TARGETVARIANT`, `BUILDPLATFORM`, `BUILDOS` and `BUILDARCH`. |
| CMD, ENTRYPOINT, SHELL | Shell or JSON command forms. SHELL takes a JSON array. |
| EXPOSE, VOLUME | Port metadata for TCP or UDP and volume paths. Publish ports explicitly at run time. |
| STOPSIGNAL, HEALTHCHECK | Stop signal, exec or shell probes with timing and retries, or NONE. |

Use `--target STAGE` to stop after a stage and `--platform PLATFORM` to
select a target platform for `FROM` and `ARG` defaults. Stages execute
in order. `--pull` refreshes base tags and `--pull=never` requires local
bases. An image retains the selected platform and metadata. Cross-platform
`RUN` execution, BuildKit mounts, secrets and heredocs are unsupported.
A normal runtime mounts tmpfs on `/tmp`. Build steps can produce
intermediate files there for a later `COPY --from`.

## Context and cache

The context filter supports ordered `.dockerignore` rules, comments,
component wildcards, recursive `**` and `!` exceptions. The recipe,
ignore file, Git metadata and zctr storage are excluded. Source traversal
through symlinks and parent paths is rejected. Check the context for
sensitive files. Build arguments are visible to build commands and are
unsuitable for secrets.

`builder ls` and `builder du` show cached steps and the size of each new
layer. Their sizes can overlap. `builder prune` drops those references
and collects unreachable objects. Tagged images and container leases
remain protected. `--no-cache` forces a rebuild and updates cache entries.

The key includes the parent manifest, instruction, stage arguments and
the selected local content or source stage. A cache hit avoids running
the command. COPY still reads local inputs. Layers use sorted paths and
normalized timestamps. Reproducible output requires pinned inputs and
deterministic commands. Time, network responses and package indexes can
still affect RUN output.
