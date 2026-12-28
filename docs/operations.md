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
mkdir -p "$HOME/.config/systemd/user"
install -m 0644 ./zctr-web.service "$HOME/.config/systemd/user/zctr-web.service"
systemctl --user daemon-reload
systemctl --user enable --now zctr-web.service
```

Generate from the installed binary. The unit pins its absolute path and
the full container ID. The user manager must have the same XDG paths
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
through the CLI. Use `zctr start` to resume it.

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
