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

The default mode uses pasta for outbound connectivity and published
ports. A named network adds private IPv4 connectivity and service
discovery. An internal-only container has no pasta connection or
published ports. A container attached to both kinds has outbound access.
Stop a container before changing its outbound mode. Explicit `host` and
`none` modes and host root filesystems cannot join a named network.

- `network create [--internal] NAME` assigns one /24 from 10.231.0.0/16.
  Avoid overlapping host routes. Each network supports 253 endpoints.
- Repeat `--network NAME` up to eight times. A following `--network-alias`
  applies to that network. `network connect [--alias NAME] NETWORK CONTAINER`
  and `network disconnect NETWORK CONTAINER` update the definition. Live
  attachment requires access to the running namespace. Stop first if
  permissions prevent joining it.
- `network ls [-q|--json]` lists networks. `network inspect NAME` shows
  names, aliases and assigned addresses. Stopped containers reserve their
  addresses. `network rm NAME` and `network prune` protect those reservations.
- The local UDP resolver on 127.0.0.11 answers A queries for active names,
  IDs and aliases. Use `name.network` to choose among networks. Qualified
  external requests go to pasta when available. Internal DNS has no TCP
  support or service records. IPv6 outbound through pasta is independent
  of the IPv4-only peer links.

## How packets travel

Each participant keeps a separate network namespace. A per-container
helper joins the private user and network namespaces through a pinned
process descriptor. It creates a [Linux TUN](https://docs.kernel.org/networking/tuntap.html)
interface per membership and exchanges IPv4 packets through per-user
Unix datagram sockets. There is no shared network daemon, host bridge,
firewall change or persistent interface. The helper watches its owner
and releases interfaces and registrations on exit. A private registration
lock distinguishes live names from records left by a crash.

This requires user namespaces, [setns via pidfd](https://man7.org/linux/man-pages/man2/setns.2.html),
an accessible `/dev/net/tun`, and a common private XDG runtime directory.
It is a local development network. Processes under the same host account
share control of the engine. Treat them as trusted. A multi-network
application can relay data between its own networks.
