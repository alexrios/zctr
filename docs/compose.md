# Compose projects

zctr implements a subset of the [Compose Specification](https://compose-spec.github.io/compose-spec/spec.html).
It reads one local YAML file with libyaml 0.2 (libyaml-0.so.2 on Debian).
Use trusted project files. A project can run build commands, publish ports
and bind host paths with the current user's permissions.

Save this as `compose.yaml` in an empty directory.

```yaml
name: hello
services:
  web:
    image: nginx:alpine
    ports: ["127.0.0.1::80"]
    healthcheck:
      test: ["CMD", "nginx", "-t"]
      interval: 2s
      retries: 5
```

```sh
zctr compose config --services
zctr compose up --wait
zctr compose ps --json
zctr port hello-web-1 80
zctr compose exec -T web nginx -v
printf 'GET / HTTP/1.0\r\n\r\n' | zctr compose exec -i -T web nc 127.0.0.1 80
zctr compose logs --tail 20 web
zctr compose down
```

`127.0.0.1::80` binds an ephemeral loopback host port to container port 80
(`zctr port hello-web-1 80` prints the assigned address).

## Commands

Use `zctr compose [-f|--file FILE] [-p|--project-name PROJECT] COMMAND`.
The default file is `compose.yaml` or `compose.yml` in the current directory,
and relative paths resolve from that file's parent directory. Project name
precedence is:

1. `-p` / `--project-name`
2. `COMPOSE_PROJECT_NAME` in the caller's environment
3. `COMPOSE_PROJECT_NAME` in `.env` next to the Compose file (overrides top-level `name:`)
4. Top-level `name:` in the Compose file
5. The Compose directory basename

The resolved parent directory and project name together form the durable
project owner key. Assign distinct project names when sharing resources from
different files in the same directory. Uncached or forced (`pull_policy: always`)
registry pulls during `compose pull`, `compose build` and `compose up`
evaluate `$XDG_CONFIG_HOME/zctr/policy.json` (see
[Signing and policy.json](images.md#signing-and-policyjson)).

| Command | Behavior |
| --- | --- |
| `config [--json\|--format=json] [-q\|--quiet] [--services]` | Validate the file and print interpolated JSON with `environment` and `build.args` values redacted. `-q` validates silently; `--services` prints services in dependency order. |
| `pull [SERVICE...]` | Pull explicit image references, skipping build-only services. |
| `build [--no-cache] [SERVICE...]` | Run the native builder for services with `build` definitions. |
| `up [-d\|--detach] [--build\|--no-build] [--force-recreate] [--remove-orphans] [SERVICE...]` | Include dependencies, pull missing images, build missing local images and start the project. Runs attached to logs by default; interrupting an attached `up` stops the selected services and exits with `128 + signal`. |
| `up --wait [--wait-timeout SECONDS]` | Detach and return once selected services satisfy startup/health conditions. `--wait-timeout` accepts `1..86400` seconds (default `60`) and also bounds `depends_on` readiness waits on `up` without `--wait`. |
| `ps [-q\|--quiet] [--json\|--format=json] [SERVICE...]` | Inspect project definitions including stopped services. JSON includes published ports. |
| `logs [-f\|--follow] [--tail N] [SERVICE...]` | Replay or follow each selected service log (exiting with `128 + signal` if interrupted). Output from multiple services can interleave. |
| `exec [-i] [-T\|-t\|-it] SERVICE COMMAND [ARG...]` | Run a command with the service's user and environment. When host stdin is a terminal, `-i` and `-t` default on; when stdin is a pipe or file (`!isatty`), pass `-i -T` to forward stdin without a PTY (`-T` alone disables TTY allocation without enabling stdin). |
| `start\|stop\|restart [SERVICE...]` | Use existing definitions. Start dependencies first (bounded by `60`s per `depends_on` condition) and stop services in reverse order. |
| `down [-v\|--volumes] [--remove-orphans]` | Stop and remove declared containers and unused project networks. Keeps named volumes unless `-v`/`--volumes` is passed. |

`up` reuses matching containers. A changed service definition, environment
file or image digest triggers replacement. Use `--build` after editing
the build context. Replacement discards the old writable layer. Store
durable data in named volumes or bind mounts. On startup failure, zctr
removes containers created by that invocation. It cannot restore a
replaced writable layer. A stopped service may have already changed a
shared volume. Anonymous volumes follow the container's lifetime.

Deleted services are orphans. zctr reports and retains them unless
`--remove-orphans` is requested. Cleanup checks recorded ownership and
references. It never removes bind sources or assumes ownership based
on a resource name.

## Supported fields

- Top-level `name`, `services`, `networks` and `volumes`. One container per
  service, up to 128 services. Plain scalars preserve their spelling.
- `image`, `pull_policy` (`missing`, `always`, `never` or `build`) and
  local `build` as a path or a map of `context`, `dockerfile`, `args`
  and `target`. See [build syntax](build.md).
- `container_name`, `command`, `entrypoint`, `working_dir`, `hostname`,
  `user`, `group_add`, `cap_add`, `cap_drop`, `stdin_open`, `tty`,
  `read_only` and `tmpfs`. A string command is split into arguments.
  Specify a shell explicitly for shell expansion.
- `environment` as a list or mapping and `env_file` as one path or a
  list. Service variables override environment files. YAML interpolation
  consults the caller's environment first and then an optional `.env` file
  (`<= 1 MiB`) next to the Compose file. Supported `.env` lines include `#`
  comments, optional `export ` prefixes, unquoted values with ` #` inline
  comments, `'single-quoted'` literal strings (no `$` expansion), and
  `"double-quoted"` expanded strings. Supported expressions are `$NAME`,
  `${NAME}`, `${NAME:-fallback}` (unset or empty), `${NAME-fallback}`
  (unset only), `${NAME:?error}` (required non-empty; fails with
  `MissingComposeVariable`), `${NAME?error}` (required set),
  `${NAME:+replacement}` (when non-empty), `${NAME+replacement}` (when set)
  and `$$` for a literal dollar sign. `.env` feeds YAML interpolation only and
  is not automatically injected into container environments unless referenced
  through `env_file` or `environment`.
- `volumes` in short syntax or maps with `type`, `source`, `target` and
  `read_only`. Declare named volumes at the top level. Bind sources must
  exist. Use `./` for relative paths.
- Short `ports` syntax, `network_mode: none` or explicit `host`,
  `networks` lists and network mappings with `aliases`. Services without
  an explicit mode or network join the project's default network. Service
  names resolve on shared [networks](networks.md). `internal: true`
  restricts a network to peers. A service needs an outbound network to
  publish ports.
- `depends_on` as a list or mapping with `condition` set to `service_started`,
  `service_healthy` or `service_completed_successfully`. Startup order is
  computed before creation. Cycles and missing dependencies fail.
- `healthcheck` with `test`, `interval`, `timeout`, `start_period`,
  `start_interval`, `retries` or `disable`. Use `restart`, `stop_signal`,
  `stop_grace_period` in whole seconds, `mem_limit`, `memswap_limit`,
  `cpus`, `cpu_shares`, `cpuset`, `pids_limit` and `ulimits` for runtime
  policy.

Unsupported directives fail validation. Examples include profiles,
external resources, secrets, deployment replicas, remote build contexts,
multiple Compose files, extension fields and YAML anchors. This is
one-shot orchestration. Individual restart policies continue to work
without a project daemon.

The [offline suite](https://github.com/alexrios/zctr/blob/main/tests/compose.py) uses a scratch image. Run
`mise run test-compose` in a normal user session for the
[three-service example](https://github.com/alexrios/zctr/blob/main/tests/compose_workloads.py) with real
PostgreSQL, Redis and HTTP requests.
