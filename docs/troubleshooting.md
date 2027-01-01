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
| UserNamespaceUnavailable, PrivateMountsUnavailable or IdMappingFailed | Check `unshare --user --map-root-user --mount true` in the intended session. On Ubuntu hosts with `kernel.apparmor_restrict_unprivileged_userns = 1`, ensure `command -v zctr` resolves to `/usr/bin/zctr` (the `.deb` profile path) or configure a manual profile per [Install and upgrade](install.md#ubuntu-apparmor-user-namespaces). |
| MissingSubordinateIds, MissingMapHelpers or UnmappedImageUser | Check `/etc/passwd` (or numeric UID entries in `/etc/subuid` and `/etc/subgid`), verify `/usr/bin/newuidmap` and `/usr/bin/newgidmap` exist at those exact paths, and check the image's `User`. Single-ID mode only represents container root. |
| InsufficientSubordinateIds | `--userns=keep-id` requires `UID < subuid_count` and `0 < GID < subgid_count` in `/etc/subuid` and `/etc/subgid`; layer extraction and `chown` also fail if an archive UID/GID exceeds the mapped range. |
| MapHelpersBlockedByNoNewPrivileges | The launching session has `NoNewPrivs` set, preventing `/usr/bin/newuidmap` and `/usr/bin/newgidmap` from changing IDs. Use a regular login session or `--userns=single`. |
| RootfsMustBeOwnedByCaller or RootfsChanged | `--rootfs DIR` must be a non-`/` directory owned by the calling UID whose device and inode remain unchanged during startup. |
| ContainerStartFailed | Read the earlier error on stderr. Check the image entrypoint, the working directory and required mounts. Try a foreground run with disposable data. |
| NoMatchingPlatform | Check `zctr image inspect IMAGE`. A previous platform-specific pull may have moved the local tag. Pull the native platform or select another reference. |
| ImageTooLarge, ContentTooLarge or TooManyLayers | See [image size and layer ceilings](images.md#local-catalog-and-garbage-collection) (`128` layers, `2 GiB` compressed layer blob, `4 GiB` uncompressed tar data, `4 MiB` JSON metadata and `4 GiB` / `4,096` outer entries for `load`, `import` and archive transports). |
| PolicyRejectedImage, SignatureRequired, InvalidImageSignature or SignatureIdentityMismatch | Check `--policy` or `$XDG_CONFIG_HOME/zctr/policy.json`, the public key and `signedIdentity`. Cached `--pull=missing` hits and `load` or `import` archives skip `policy.json`; pass `--pull=always` to re-verify against the registry. See [signing and policy.json](images.md#signing-and-policyjson). |
| EngineStorageBindForbidden, EngineStorageBuildForbidden or EngineStorageWriteForbidden | Bind mounts, `builder add`/`builder copy` host sources, build contexts and output files (`save`, `export`, `cp`, `copy`, `image keygen`) cannot point inside or enclose the engine's XDG config, cache, data or runtime directories. |
| OverlaySetupFailed or OverlayWhiteoutsUnsupported | Verify support for rootless OverlayFS, user xattrs and whiteouts on the cache and data filesystems. |
| UnsafeRuntimeDirectory | Check the owner (`UID`) and `0700` mode of the `zctr` directories under `$XDG_CONFIG_HOME`, `$XDG_CACHE_HOME`, `$XDG_DATA_HOME` and `$XDG_RUNTIME_DIR` (or `/tmp/zctr-runtime-<UID>`). |

## Network and resources

Use `zctr port NAME` to check the selected host address and port. A port
already in use can prevent startup. For local development, request a free
loopback port with `-p 127.0.0.1::80`. Check `pasta --version`, access to
`/dev/net/tun` and host DNS. If `pasta` rejects signals from the named `zctr`
AppArmor profile (`apparmor="DENIED" operation="signal" profile="pasta" peer="zctr"`),
including after installing the `.deb` package, see the
[`local/pasta` note](install.md#ubuntu-apparmor-user-namespaces). If nested
containers inside `docker:dind` time out on outbound TCP while `dockerd` pulls
and `--network=host` succeed under `passt 0.0~git20240220` (Ubuntu 24.04),
`pasta` emits a spurious `flags=0x00` TCP frame that makes `nf_conntrack` reset
forwarded `docker0` → `pasta` flows; upgrade `passt` or apply
`iptables -t raw -A PREROUTING -p tcp --tcp-flags ALL NONE -j DROP` inside the
DinD container. Compare with a cached image launched using
`--network=none --pull=never` to isolate networking. Named private networks
use [dual-stack networks and scoped DNS](networks.md).

For resource errors, check `zctr system info` and `cat /proc/self/cgroup`.
The user delegation must include each requested v2 controller. A controller
available at the root may be absent from the user's subtree; for example,
systemd delegates `cpu memory pids` by default unless an administrator
adds `cpuset` to `user@.service` (`Delegate=cpu cpuset io memory pids`; see
[Install](install.md#systemd-cgroup-v2-cpuset-delegation)). A
`--cpuset-cpus` or `--cpuset-mems` request must fit host topology
(`InvalidCgroupValue`) and match `cpuset.*.effective` (`CpuSetNotEffective`).
zctr rejects unavailable or malformed limits with exit status 125.
An exit of 137 alone does not prove an OOM kill. Check the `oom_killed`
field from `inspect` and the memory counters in `stats` while running.

## Interrupted operations

- For `ContainerRunning`, `ContainerBusy` or `ActiveInAnotherSession`, check
  the original session, other clients and any user service. Close a live
  filesystem view with `zctr unmount NAME` before restarting or removing it.
- For `ContainerStopTimeout`, the workload or its supervisor teardown exceeded
  the `10s` post-`SIGKILL` exit or `waitIdle` ceiling (after `--stop-timeout`
  elapsed). Inspect remaining processes and cgroup state before retrying
  `stop` or `start`.
- After supervisor loss a workload can still be alive. Use `inspect` and
  `stop` to reconcile it. A lost exit status appears as `runtime-lost` and
  `wait` may return `ExitCodeUnavailable`. Once the workload has exited,
  `start` reuses the saved writable layer. It can reclaim the container's
  empty, private cgroup in the same delegation. A populated group stays
  protected. Avoid deleting runtime files while a workload is live.
- Runtime directory loss removes ephemeral logs. Keep the persistent
  definition, volume data, private image cache and image leases. Start
  the saved container by name or full ID. Pre-`c96e563` runtime-only
  containers have no persistent definition (`LegacyContainerNotRestartable`)
  and must be recreated from their launch options.
- For a failed pull, retry the same reference. Partial downloads can resume
  if the registry supports ranges. For a digest or cache mismatch
  (`InvalidLayerCache`), stop using the affected content, verify the trusted
  source and pull the pinned digest again. See
  [cache recovery](images.md#local-catalog-and-garbage-collection).
- Use `zctr system df` and `zctr gc --dry-run` before reclaiming space.
  `zctr volume prune` deletes unreferenced named volumes too. A failed
  Compose project can have persistent data even after all services stop.
