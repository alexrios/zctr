# Named networks

```sh
zctr network create app
zctr network create --internal db
zctr run -d --name cache --network db --network-alias redis redis:alpine
zctr run -d --name client --network app alpine sleep 600
zctr network connect db client
zctr exec client nslookup redis
zctr network inspect db
zctr network disconnect db client
zctr rm -f client
zctr rm -f cache
zctr network rm db
zctr network rm app
```

The default mode uses `pasta` for
[default networking and port publishing](usage.md#networking). A named
network adds private dual-stack IPv4 and ULA IPv6 connectivity plus service
discovery. An internal-only container has no `pasta` connection or published
ports. A container attached to both an internal and an external named network
keeps outbound `pasta` access. Stop a container before changing whether it has
outbound access (`StopToChangeOutboundAccess`). Explicit `host` and `none`
modes and `--rootfs` containers cannot join a named network.

- `network create [--internal] [--ipv6[=true|false]] [-d|--driver bridge] [-o|--opt KEY=VAL] [--label KEY[=VAL]] [--subnet CIDR] [--gateway IP] NAME`
  assigns one `/24` IPv4 subnet from `10.231.1.0/24` through `10.231.254.0/24`
  and, by default (`--ipv6=true`; note Compose `enable_ipv6` defaults to
  `false`), a matching Unique Local Address (ULA, RFC 4193) IPv6 `/64` subnet
  `fd7a:6374:7200:<prefix>::/64` (lowercase unpadded hex `<prefix>`, up to
  **254** named networks, `NetworkLimit`). `-d`/`--driver` accepts `bridge` or
  `zctr` (`UnsupportedNetworkDriver` otherwise). `-o`/`--opt` (up to **32**
  entries, `InvalidNetworkOption`) persists options such as
  `com.docker.network.driver.mtu` for both native and Docker-view `options`.
  `--label` (repeatable, validated with the same rules as container labels)
  persists labels for `inspect`, `ls --json` and `--filter label=...`.
  `--subnet` and `--gateway` (up to **8** each) are validated strictly for
  IPv4 (`0..32`) / IPv6 (`0..128`) CIDR syntax (`InvalidSubnet`), IP literal
  syntax (`InvalidGateway`), and gateway-in-subnet membership when a matching
  address family is given (`GatewayOutsideSubnet`); `zctr` still allocates
  container addresses from its `10.231.<prefix>.0/24` and
  `fd7a:6374:7200:<prefix>::/64` pools. Avoid overlapping host routes. Each
  network supports up to **253** container endpoints (`.2` through `.254`,
  `NetworkFull`).
- Repeat `--network NAME` (or alias `--net NAME`) up to **eight** times per
  container (`NetworkLimit`). Each `--network` accepts up to **16**
  `--network-alias` names (`InvalidNetworkAlias`). `network connect [--alias NAME] NETWORK CONTAINER`
  (up to 16 `--alias` flags) and `network disconnect NETWORK CONTAINER` update
  the saved definition and, when running, hot-update the namespace helper if
  the kernel permits [setns via pidfd](https://man7.org/linux/man-pages/man2/setns.2.html)
  (a Linux process file descriptor).
- `network ls [-q|--json|-f|--format FORMAT] [--filter KEY=VALUE]` lists named
  networks. Global `-q` applies unless `-q`/`--quiet`, `--json`, `--format`, or
  `--format=...` is present. `--filter` supports `name=...` (leading `^` /
  trailing `$` anchor matching, not general regexes), `driver=bridge|zctr`,
  `label=KEY` and `label=KEY=VALUE`.
- Native `network ls --json` and `network inspect NAME [NAME...]` show `ipv6`,
  `ipv6_subnet` (or `null`), `options`, `labels`, and member IDs, names, aliases,
  IPv4/IPv6 addresses and active state. Single-target `network inspect NAME`
  returns one JSON object; multiple targets validate every name and return a
  JSON array (or a Docker-compatible array/Go-template view when invoked via the
  `docker` shim or with `--format`). Stopped containers keep their address
  reservations; `network rm NAME` (`NetworkInUse`) and `network prune` skip
  networks with saved or running members.
- For port publishing (`-p` / `--publish`), `HOST_IP:CONTAINER_PORT` and
  `[IPV6]:CONTAINER_PORT` (case-insensitive `/tcp` or `/udp`) allocate an
  ephemeral host port (`0`); see [Networking](usage.md#networking).
- The local UDP resolver on `127.0.0.11:53` answers `A` and (when IPv6 is
  enabled) `AAAA` queries (case-insensitive) for active container/Compose
  service names, network aliases, **32-character full container IDs** and
  **12-character short IDs**. Queries for a known name whose requested record
  family is absent (for example `AAAA` on an `--ipv6=false` network) return
  RFC 4074 `NOERROR` with zero answers (`NODATA`) instead of `NXDOMAIN`.
  Query `name.network` to disambiguate across multiple networks. Qualified
  external queries are forwarded to `pasta` (`169.254.1.1:53`) when outbound
  access is enabled; internal-only networks return `NXDOMAIN`. Internal DNS
  supports UDP `A`/`AAAA` queries only (no TCP or `SRV` records). All
  containers attached to a named user network—including outbound
  `--privileged` containers—use `127.0.0.11:53` (default-network containers
  without a named network query `169.254.1.1` directly); see
  [Known limits (DinD and kind)](usage.md#known-limits-dind-and-kind) for
  `--privileged` `/etc/resolv.conf` caveats.

## Host gateway and `/etc/hosts`

By default, `pasta` runs with `--no-map-gw`, preventing containers from
reaching host loopback services through the default gateway IP. Pass
`--add-host HOST:IP` (repeatable; `IP` may be an IPv4/IPv6 literal or
`host-gateway`) or `--host-gateway` (maps both `host.docker.internal` and
`host.containers.internal` to `host-gateway`) to opt in. Only when
`host-gateway` is requested does `zctr` omit `--no-map-gw` and resolve the
gateway IP from `/proc/net/route` inside the container namespace (or
`127.0.0.1` under `--network=host`; fails with `HostGatewayUnavailable` on
`--network=none` or internal-only networks). For non-`--rootfs` image runs,
`zctr` generates a private `hosts` file and bind-mounts it read-only at
`/etc/hosts` whenever custom entries are set or `--network` is not `none`
(`--add-host`/`--host-gateway` are ignored on `--rootfs` runs).

## How packets travel

Each participant keeps a separate network namespace. A per-container helper
joins the private user and network namespaces through a pinned `pidfd` and
creates a non-persistent [Linux TUN](https://docs.kernel.org/networking/tuntap.html)
interface (`zctr<prefix>`) per membership. It assigns IPv4 (and, when enabled,
IPv6 `/64` after clearing namespace `disable_ipv6` and `accept_dad`), then
exchanges IPv4/IPv6 packets (up to `65536` bytes) over Unix datagram sockets
(`<slot>.sock`) and flock-locked `<slot>.member` files under
`$XDG_RUNTIME_DIR/zctr/links/<network-key>/` (or `/tmp/zctr-runtime-<UID>`
mode `0700` when `XDG_RUNTIME_DIR` is unset). Spoofed or out-of-subnet packets
are dropped, so multi-node Kubernetes Pod CIDRs require an encapsulating
Container Network Interface (CNI) unless routed subnets are added.
There is no shared network daemon, host bridge, firewall rule or persistent
interface. The helper watches its owner and releases interfaces and locks on
exit.

This requires user namespaces, `setns` via `pidfd`,
an accessible `/dev/net/tun`, and a common private runtime directory. Named
networks isolate containers from external networks and other Linux UIDs, **not**
from processes running under the same host UID: any host process sharing the
caller's UID can reach those `0700` Unix sockets and engine state files. A
container attached to multiple networks can also relay traffic between them.
