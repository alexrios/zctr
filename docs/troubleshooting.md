# Troubleshooting

Start in the same account and session that created the container.

```sh
zctr version
zctr system info
zctr config show
zctr ps -a
zctr inspect NAME
zctr logs --tail 50 NAME
zctr events --container NAME --since 15m
```

Add `--debug` before a command to report its name, duration and result.
`--diagnostics=json` puts the diagnostic on the last line of stderr.
Inspect logs and commands for private values before sharing them.
A foreground process returns its exit code. CLI and setup errors return 125.

## Startup and identity

| Symptom | Check |
| --- | --- |
| RequiresUnprivilegedUser | Use a regular account with a nonzero real and effective UID. |
| UserNamespaceUnavailable or PrivateMountsUnavailable | Check `unshare --user --map-root-user --mount true` in the intended session. Consult the host administrator about available user namespaces. |
| MissingSubordinateIds, MissingMapHelpers or UnmappedImageUser | Check both subordinate ranges, `command -v newuidmap newgidmap` and the image's user. Single-ID mode only represents container root. |
| MapHelpersBlockedByNoNewPrivileges | The launching session prevents map helpers from changing IDs. Use a regular user session that permits the installed helpers. |
| ContainerStartFailed | Read the earlier error on stderr. Check crun, the image entrypoint, the working directory and required mounts. Try a foreground run with disposable data. |
| NoMatchingPlatform | Check `zctr image inspect IMAGE`. A previous platform-specific pull may have moved the local tag. Pull the native platform or select another reference. |
| OverlaySetupFailed or OverlayWhiteoutsUnsupported | Verify support for rootless OverlayFS, user xattrs and whiteouts on the cache and data filesystems. |
| UnsafeRuntimeDirectory | Check the owner and modes of the zctr directories under the XDG paths. Use a separate private directory for each account. |

## Network and resources

Use `zctr port NAME` to check the selected host address and port. A port
already in use can prevent startup. For local development, request a free
loopback port with `-p 127.0.0.1::80`. Check `pasta --version`, access to
`/dev/net/tun` and host DNS. Compare with a cached image launched using
`--network=none --pull=never` to isolate networking. Named private networks
use [IPv4 and scoped DNS](networks.md).

For resource errors, check `zctr system info` and `cat /proc/self/cgroup`.
The user delegation must include each requested v2 controller. A controller
available at the root may be absent from the user's subtree; for example,
systemd delegates `cpu memory pids` by default unless an administrator
adds `cpuset` to `user@.service` (`Delegate=cpu cpuset memory pids`). A
`--cpuset-cpus` or `--cpuset-mems` request must match the effective set.
zctr rejects unavailable or malformed limits with exit status 125.
An exit of 137 alone does not prove an OOM kill. Check the `oom_killed`
field from `inspect` and the memory counters in `stats` while running.

## Interrupted operations

- For `ContainerRunning`, `ContainerBusy` or `ActiveInAnotherSession`, check
  the original session, other clients and any user service. Close a live
  filesystem view with `zctr unmount NAME` before restarting or removing it.
- After supervisor loss a workload can still be alive. Use `inspect` and
  `stop` to reconcile it. A lost exit status appears as `runtime-lost` and
  `wait` may return `ExitCodeUnavailable`. Once the workload has exited,
  `start` reuses the saved writable layer. It can reclaim the container's
  empty, private cgroup in the same delegation. A populated group stays
  protected. Avoid deleting runtime files while a workload is live.
- Runtime directory loss removes ephemeral logs. Keep the persistent
  definition, volume data, private image cache and image leases. Start
  the saved container by name or full ID. Legacy runtime-only containers
  need to be recreated from their launch options.
- For a failed pull, retry the same reference. Partial downloads can resume
  if the registry supports ranges. For a digest or cache mismatch, stop
  using the affected content, verify the trusted source and pull the pinned
  digest again. See [cache recovery](usage.md#images-and-cache).
- Use `zctr system df` and `zctr gc --dry-run` before reclaiming space.
  `zctr volume prune` deletes unreferenced named volumes too. A failed
  Compose project can have persistent data even after all services stop.
