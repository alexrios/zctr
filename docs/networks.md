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
network adds private IPv4 connectivity and service discovery. An
internal-only container has no `pasta` connection or published ports. A
container attached to both an internal and an external named network keeps
outbound `pasta` access. Stop a container before changing whether it has
outbound access (`StopToChangeOutboundAccess`). Explicit `host` and `none`
modes and `--rootfs` containers cannot join a named network.

- `network create [--internal] NAME` assigns one `/24` subnet from
  `10.231.1.0/24` through `10.231.254.0/24` (up to **254** named networks,
  `NetworkLimit`). Avoid overlapping host routes. Each network supports up to
  **253** container endpoints (`.2` through `.254`, `NetworkFull`).
- Repeat `--network NAME` up to **eight** times per container (`NetworkLimit`).
  Each `--network` accepts up to **16** `--network-alias` names
  (`InvalidNetworkAlias`). `network connect [--alias NAME] NETWORK CONTAINER`
  (up to 16 `--alias` flags) and `network disconnect NETWORK CONTAINER` update
  the saved definition and, when running, hot-update the namespace helper if
  the kernel permits `setns` via `pidfd`.
- `network ls [-q|--json]` (also honoring global `-q|--quiet`) lists named
  networks. `network inspect NAME` shows member IDs, names, aliases, IPv4
  addresses and active state as JSON. Stopped containers keep their address
  reservations; `network rm NAME` (`NetworkInUse`) and `network prune` skip
  networks with saved or running members.
- The local UDP resolver on `127.0.0.11:53` answers `A` queries
  (case-insensitive) for active container/Compose service names, network
  aliases, **32-character full container IDs** and **12-character short IDs**.
  Query `name.network` to disambiguate across multiple networks. Qualified
  external queries are forwarded to `pasta` (`169.254.1.1:53`) when outbound
  access is enabled; internal-only networks return `NXDOMAIN`. Internal DNS
  supports UDP `A` queries only (no TCP or `SRV` records), and outbound IPv6
  through `pasta` is independent of the IPv4-only peer links.

## How packets travel

Each participant keeps a separate network namespace. A per-container helper
joins the private user and network namespaces through a pinned `pidfd`,
creates a non-persistent [Linux TUN](https://docs.kernel.org/networking/tuntap.html)
interface (`zctr<prefix>`) per membership, and exchanges IPv4 packets over
Unix datagram sockets (`<slot>.sock`) and flock-locked `<slot>.member` files
under `$XDG_RUNTIME_DIR/zctr` (or `/tmp/zctr-runtime-<UID>` mode `0700` when
`XDG_RUNTIME_DIR` is unset), dropping packets outside the endpoint's `/24`
address. There is no shared network daemon, host bridge, firewall rule or
persistent interface. The helper watches its owner and releases interfaces
and locks on exit.

This requires user namespaces, [setns via pidfd](https://man7.org/linux/man-pages/man2/setns.2.html),
an accessible `/dev/net/tun`, and a common private runtime directory. Named
networks isolate containers from external networks and other Linux UIDs, **not**
from processes running under the same host UID: any host process sharing the
caller's UID can reach those `0700` Unix sockets and engine state files. A
container attached to multiple networks can also relay traffic between them.
