# Operations

## Logs and resource views

```sh
zctr run -d --name worker --log-max-size 1MiB --log-max-files 2 alpine \
  sh -ec 'echo ready; sleep 30'
zctr logs --tail 50 --timestamps worker
zctr logs --since 15m --stream stderr --json worker
zctr stats --no-stream --json worker
zctr top worker
zctr rm -f worker
```

`logs [-f|--follow] [-n|--tail N|all] [-t|--timestamps] [--since TIME] [--until TIME] [--stream stdout|stderr|tty|combined] [--json] CONTAINER`
reads output captured by `--log-driver=local` (the detached default).
Foreground runs and `--log-driver=none` containers discard log files and
return `LogsUnavailable`. Logs persist across `stop` and workload exit until
`zctr rm`.

- Time filters accept UTC RFC 3339 timestamps (`...Z`), Unix seconds (including
  fractions), or relative durations (`ms`, `s`, `m`, `h`, `d`). `--since` is
  **inclusive** and `--until` is **exclusive** (unlike `events --until`, which
  is inclusive); `-f` stops once `--until` is reached. `--tail N` counts lines
  in the selected output (`--tail all` replays all retained lines).
- Plain `logs` writes raw captured bytes in order without added newlines.
  `--json` emits JSON Lines with UTC `time`, `stream` (`stdout`, `stderr`,
  `tty` or `combined`), `log`, `encoding` (`utf-8` or `base64` for non-UTF-8
  bytes) and `partial` (`true` when a capture or rotation split a line).
- Each detached container keeps up to **30 MiB** by default across **three
  10 MiB** files (`--log-max-size`, `--log-max-files`), reusing files in place
  so stalled followers cannot retain extra disk generations (an overtaken
  follower reports skipped bytes on stderr and resumes at the oldest retained
  byte). A circular index (`8 + 32 * capacity` bytes) caps at **65,536**
  captures or the byte budget; older unindexed bytes remain readable as
  `combined` raw output and are skipped by time filters. If disk writes fail,
  `zctr-watch` drains and discards subsequent output so the workload does not
  block, and `logs` reports `LogWriteFailed`. Containers started with the
  pre-`c96e563` single-file logger remain readable; recreate them to enable
  rotation.
- **Detached stdio-hold behavior:** the `zctr-watch` subreaper polls container
  `stdout`/`stderr` pipes (or PTY master) until EOF before reaping the
  container init process, recording exit status, or triggering `--restart`.
  Background children inside the container that keep inherited `stdout` or
  `stderr` descriptors open after PID 1 exits delay container exit and restart
  until those descriptors close or `zctr stop` terminates the container; redirect
  background daemons to `/dev/null` or files when detaching inside a workload.

`stats [--no-stream] [--json] CONTAINER` samples point-in-time cgroup v2
counters (`cpu_usec`, `memory_bytes`, `pids`, `oom_kills`; `--no-stream` is a
no-op compatibility flag because `stats` always emits one snapshot).
`top [--json] CONTAINER` lists host PIDs and `/proc/<pid>/comm` names across
`payload/cgroup.procs` and any nested cgroup v2 subdirectories created inside
`payload/` (up to `4096` directories and depth `64`, covering `systemd` and
nested runtimes). Both require a running container and
delegated user-session cgroup v2 controllers (`CgroupDelegationUnavailable`
otherwise); see [Resource limits](usage.md#resource-limits).

## Health

```sh
zctr run -d --name web --health-cmd 'wget -qO- http://127.0.0.1/ >/dev/null' \
  --health-start-period 15s --health-interval 10s --health-timeout 2s \
  --health-retries 3 --restart on-failure:5 nginx:alpine
zctr healthcheck run web
zctr inspect web
zctr events --container web --since 15m --json
```

The image can provide a CMD or CMD-SHELL health check. CLI settings
override individual fields. Use `--no-healthcheck` to disable the check.
The command runs inside the container as its configured user. Include
the probe program in the image. The default interval and timeout are
30 seconds. Three consecutive failures set the status to unhealthy.
Success resets the failure count. During the start period, failures
before the first success do not count. The start period defaults to
zero. `--health-start-interval` defaults to 5 seconds. Use integer
durations such as `250ms`, `10s`, `5m` or `1h`, up to one day.

A per-container `zctr-health` timer runs only for a configured check. The
manual `healthcheck run` command returns 0 on success, 1 on probe failure and
125 on an engine error; timeouts record exit code `124`. The engine discards
probe output and updates `health.json` (`status`, `failing_streak`,
`checked_at_ms`, `exit_code`, `timed_out`). Probes run via embedded `libcrun`
inside the container's PID and mount namespaces: on timeout `zctr` kills direct
descendants of the probe process, **but processes that double-fork detach from
the probe tree, reparent to container PID 1, and survive timeout cleanup**,
counting against `--pids-limit` (`pids.max`) and leaving zombies if PID 1 does
not reap children. Use short, single-process foreground probes, and check
`checked_at_ms` freshness alongside `status` in `zctr inspect` because
`zctr-health` is not automatically restarted if killed externally.

## Restart and shutdown

`--restart` accepts `no` (default), `on-failure`, `on-failure:N`, `always`
and `unless-stopped`. The optional positive N counts retries after the
initial attempt. An unhealthy state alone leaves the workload running.
Retries start after 100 ms, double to a maximum of 30 seconds and reset
the delay after 10 seconds of uptime. The restart count persists across
manual starts. Explicit stop requests cancel pending retries. Combining
a restart policy with `--rm` fails.

The per-container supervisor lives only for the workload and its
automatic retries. To start a persistent container when the user
manager starts, generate a user unit and review it before installation.

```sh
zctr generate systemd web > zctr-web.service
systemd-analyze --user verify ./zctr-web.service
mkdir -p "$HOME/.config/systemd/user"
install -m 0644 ./zctr-web.service "$HOME/.config/systemd/user/zctr-web.service"
systemctl --user daemon-reload
systemctl --user enable --now zctr-web.service
```

Generate from the installed binary. The unit pins its absolute path and
the full container ID, and sets `Delegate=yes` so `systemd --user`
propagates delegated cgroup v2 controllers (including `cpuset`) to
`app.slice`. The user manager must have the same XDG paths
and access to the runtime tools. Create the container (or stop an
existing container that does not use `unless-stopped`) before starting
the unit. Explicit stops through `systemctl --user stop` or
`zctr stop` exit with status 0 so the unit reaches `inactive` cleanly,
while workload crashes propagate their nonzero exit code. To remove the
service, run `systemctl --user disable --now zctr-web.service`, delete
the unit file and reload the user manager.

Starting at boot before login depends on an existing user manager,
for example through administrator-configured lingering
(`loginctl enable-linger`). zctr changes no login settings. Verifying
pre-login activation, fresh `/run/user/$UID` creation by `systemd-logind`
and OverlayFS recovery across a power cycle requires a physical host
reboot. An `unless-stopped` unit skips a container previously stopped
through the CLI. Use `zctr start` to resume it. For on-demand Docker Engine
API access via systemd socket activation, use `zctr generate systemd-socket`
(see [Engine API](api.md#systemd-socket-activation)).

## History and storage

`events [--json] [--container ID_OR_NAME] [--since TIME] [--until TIME]`
reads the last two 1 MiB generations (`events.jsonl` and `events.1.jsonl`) of
lifecycle events. Unlike `logs --until` (exclusive), both `--since` and
`--until` on `events` are **inclusive**. Pass a container ID (or prefix) to
follow events across a rename; `--json` emits one JSON object per line.

`system info`, `system df` and `version` accept `--json`. Disk usage counts
allocated 512-byte blocks (`statx`) and counts hard links once; `skipped`
counts entries unreadable from the host user namespace (such as
subordinate-UID directories). Sizes can change during a live scan.
`system prune [-f|--force] [--dry-run|--volumes]` runs
[local image garbage collection](images.md#local-catalog-and-garbage-collection):
it retains tagged images, untagged digest pins (`refs/*`), saved containers and
their writable data/leases, **and cached build steps (`build-v1`) until
`zctr builder prune` is run**. Passing `--volumes` also deletes unreferenced
anonymous and named volumes (`VolumePruneDryRunUnsupported` if combined with
`--dry-run`).
