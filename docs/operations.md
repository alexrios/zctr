# Operations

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

A per-container timer runs only for a configured check. The manual
command returns 0 on success, 1 on probe failure and 125 on an engine
error. Timeout is recorded as 124. Status includes the last check time
and failure count. The engine discards probe output. Use short,
foreground checks. Probes should never spawn persistent background work.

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
```

Generate from the installed binary. The unit pins its absolute path and
the full container ID. The user manager must have the same XDG paths
and access to the runtime tools. Stop the existing container before
starting the unit. Installation under `~/.config/systemd/user/` and
enabling it with `systemctl --user` are optional operator actions.
Starting at boot before login depends on an existing user manager,
for example through administrator-configured lingering. zctr changes
no login settings. An `unless-stopped` unit skips a container previously
stopped through the CLI. Use `zctr start` to resume it.

## History and storage

`events [--json] [--container ID_OR_NAME] [--since TIME] [--until TIME]`
reads the last two 1 MiB generations of lifecycle events. Use an ID to
follow events across a rename. The JSON form emits one object per line.

`system info`, `system df` and `version` accept `--json`. Disk usage
counts allocated blocks and counts hard links once. The skipped column
indicates inaccessible paths such as subordinate-owned directories.
Sizes can change during the scan. `system prune --dry-run` previews
unreachable image objects. `system prune` retains tagged images,
containers and their writable data. `--volumes` also deletes unreferenced
volumes, including named volumes, and cannot be combined with dry run.
