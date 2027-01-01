# Docker-compatible Engine API

zctr stays daemonless by default. When a tool such as Testcontainers, an SDK, or
the `docker` CLI expects a Docker Engine Unix socket, start an opt-in,
on-demand listener with `zctr api serve`.

```sh
# Foreground listener on $XDG_RUNTIME_DIR/zctr/docker.sock
zctr api serve --idle-timeout 60s

# Point docker or an SDK at the socket
export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/zctr/docker.sock"
docker version
docker info
```

## Security model

- The listener binds a Unix socket with mode `0600` inside a private `0700`
  directory.
- Every accepted connection is checked with
  [`SO_PEERCRED`](https://man7.org/linux/man-pages/man7/unix.7.html) (the Linux
  socket option returning kernel-verified peer process credentials). Connections
  whose peer UID differs from the UID running `zctr api serve` are dropped
  silently without an HTTP response.
- Any same-UID process that can reach `docker.sock` has full engine authority,
  including rootless `--privileged`, bind mounts, devices, sysctls, capabilities
  and `NetworkMode: "host"`. Do not bind-mount `docker.sock` into untrusted
  containers.
- Request headers are capped at `32 KiB` and `128` header lines, JSON bodies at
  `4 MiB`, and streaming tar bodies (`POST /build`, `PUT /containers/{id}/archive`)
  at `512 MiB`.
- `SIGINT` and `SIGTERM` are handled via `sigaction` with an atomic flag rather
  than `sigprocmask`, so spawned containers and network helpers inherit a clean
  signal mask.
- Lightweight endpoints (`GET|HEAD /_ping`, `GET /version`,
  `POST /containers/{id}/exec`, and `GET /exec/{id}/json`) are served
  in-process. All other engine operations
  spawn `/proc/self/exe` (most with
  [`--diagnostics=json`](cli.md#scripts-and-output)) so each
  operation runs in a separate child process address space with fresh locks and
  memory; `POST /containers/{id}/exec` records metadata in a server-lifetime
  arena until the server exits.
- `POST /images/create` delegates to `/proc/self/exe --diagnostics=json pull -q`
  (which always pulls with `--pull=always` and evaluates
  `$XDG_CONFIG_HOME/zctr/policy.json`). `POST /containers/create` delegates to
  `create` with the default `--pull=missing`, evaluating `policy.json` on
  uncached pulls and bypassing it on cached hits.
- Temporary build and archive staging uses a private `0700` directory
  (`zctr-api-work`) in the parent directory of `$XDG_RUNTIME_DIR/zctr` (so it
  stays outside protected engine storage); each per-request subdirectory and
  the empty `zctr-api-work` wrapper are removed on request completion or error.

## Flags

| Flag | Purpose |
| --- | --- |
| `--socket PATH` | Absolute Unix socket path (defaults to `$XDG_RUNTIME_DIR/zctr/docker.sock`, or `/tmp/zctr-runtime-<uid>/docker.sock` if `$XDG_RUNTIME_DIR` is unset). |
| `--idle-timeout DURATION` | Exit cleanly with status `0` if no connections arrive within the duration (e.g. `60s`, `500ms`; clamped to `i32` ms ≈ 24.8 days). Wait indefinitely when omitted. |
| `--once` | Serve a single authorized connection (UID-verified) and exit `0`. |

## systemd socket activation

`zctr generate systemd-socket [--socket PATH]` prints both paired user units
(`zctr-api.socket` and `zctr-api.service`) to stdout, separated by `# Save as ...`
comments. Save each section into `$HOME/.config/systemd/user/`, then reload and
enable the socket:

```sh
systemctl --user daemon-reload
systemctl --user enable --now zctr-api.socket
```

When the systemd socket activation environment variables `LISTEN_FDS=1` and
`LISTEN_PID` (matching the server PID) are set, `zctr api serve` adopts
descriptor `3`, ignores `--socket`, still enforces `SO_PEERCRED`, and leaves
socket removal to systemd.

## Supported endpoints

Optional `/v1.<digits>` prefixes (for example `/v1.45/...`) are stripped before
routing. The server advertises API version `1.47` (`MinAPIVersion: 1.24`).

- System: `GET|HEAD /_ping`, `GET /version`, `GET /info`, `GET /events`
  (returns a finite JSON snapshot from `events.jsonl`)
- Images & build: `GET /images/json`, `GET /images/{name}/json`,
  `POST /images/create`, `POST /images/{name}/tag`, `DELETE /images/{name}`,
  `POST /images/prune`, `POST /build`
- Containers:
  - `GET /containers/json` accepts `all`, `limit` and `filters` (`id`, `name`,
    `status`, `label`; unknown `status` values are ignored).
  - `POST /containers/create` accepts `name`, `Labels` and `HostConfig`
    (`AutoRemove`, `ReadonlyRootfs`, `Privileged`, `SecurityOpt`, `Sysctls`,
    `Devices`, `CgroupnsMode`, `ShmSize`, `ExtraHosts`, `Mounts` for
    `bind`/`volume`/`tmpfs`, `NetworkMode` ignoring `"default"`/`"bridge"`,
    `PortBindings`, `PublishAllPorts`, `Binds`, `Tmpfs`, `CapAdd`, `CapDrop`,
    `Memory`, `NanoCpus`, `CpuShares`, `CpusetCpus`, `PidsLimit` and
    `RestartPolicy`).
  - Lifecycle and inspection: `GET /containers/{id}/json`,
    `POST /containers/{id}/{start,stop,restart,kill,pause,unpause,rename,wait}`,
    `DELETE /containers/{id}`, and `GET /containers/{id}/logs` (`stdout`
    defaults to `true`, `stderr` defaults to `false`; 8-byte Docker
    multiplexed framing when `tty` is false).
- Exec & archives: `POST /containers/{id}/exec` (supports `Privileged`),
  `POST /exec/{id}/start`, `GET /exec/{id}/json`,
  `GET|PUT /containers/{id}/archive`
- Volumes & networks: `GET /volumes`, `POST /volumes/create`,
  `GET|DELETE /volumes/{name}`, `POST /volumes/prune`, `GET /networks`,
  `POST /networks/create`, `GET|DELETE /networks/{id}`,
  `POST /networks/{id}/{connect,disconnect}`, `POST /networks/prune`

## Labels and `create --rm`

`zctr run` and `zctr create` accept repeatable `-l KEY[=VALUE]` /
`--label KEY[=VALUE]` flags (bare `KEY` sets `""`, keys are 1–255 bytes without
NUL/newlines/`=`, values up to 4096 bytes without NUL/newlines, max 128 labels
after merging over image `Labels`). `zctr inspect` emits `labels` as a JSON
object, and `zctr ps` supports `--filter label=KEY` (presence) and
`--filter label=KEY=VALUE` (exact match). Containers created with
`zctr create --rm` remain inspectable and filterable while in state `created`
and are removed automatically after they start and exit.

## Known limits

- Live log streaming (`follow=1`) and interactive PTY hijacking
  (`Connection: Upgrade`) over the HTTP API are not yet implemented.
- `POST /images/prune`, `POST /volumes/prune`, and `POST /networks/prune`
  run the real cleanup commands but currently return empty deleted arrays and
  `SpaceReclaimed: 0`.
- `GET /containers/{id}/archive` buffers the response tarball up to `64 MiB`.
- `DELETE /containers/{id}` honors only `?force=` and ignores `?v=`.
- `POST /networks/create` honors only `Internal` and ignores `EnableIPv6`
  (defaulting to `network create`'s `--ipv6=true`).
- `GET /info` emits three `SecurityOptions` entries (`name=rootless`,
  `name=seccomp,profile=default`, `name=userns`), omitting `name=cgroupns`
  present in `zctr system info --json`. `name=seccomp,profile=default` is
  emitted for compatibility and reflects `zctr`'s fixed seccomp denylist
  rather than Docker's allowlist or per-container
  `--privileged`/`seccomp=unconfined` overrides.
