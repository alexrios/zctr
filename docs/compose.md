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
zctr compose logs --tail 20 web
zctr compose down
```

## Commands

Use `zctr compose [-f FILE] [-p PROJECT] COMMAND`. The default file is
`compose.yaml` or `compose.yml` in the current directory. Relative paths
start at the file's parent directory. The project name comes from `-p`,
`COMPOSE_PROJECT_NAME`, `name` or the directory basename, in that order.
The directory and project name together identify the owner. Assign distinct
names when projects would otherwise use the same resources.

| Command | Behavior |
| --- | --- |
| `config [--json]` | Validate the file and print interpolated JSON. Environment and build argument values are redacted. Other fields, including commands, are visible. Use `-q` to validate silently or `--services` for dependency order. |
| `pull [SERVICE...]` | Pull explicit image references, skipping build-only services. |
| `build [--no-cache] [SERVICE...]` | Run the native builder for services with build definitions. |
| `up [-d] [--build\|--no-build] [--force-recreate] [--remove-orphans] [SERVICE...]` | Include dependencies, pull missing images, build missing local images and start the project. Run attached to logs by default. Interrupting the foreground client stops the selected services. |
| `up --wait [--wait-timeout SECONDS]` | Return after startup and configured health checks. The default timeout is 60 seconds per condition. The services continue running. |
| `ps [-q\|--json] [SERVICE...]` | Inspect project definitions including stopped services. JSON includes published ports. |
| `logs [-f] [--tail N] [SERVICE...]` | Replay or follow each selected log. Output from multiple services can interleave. |
| `exec [-T\|-it] SERVICE COMMAND [ARG...]` | Run a command with the service's user and environment. A terminal is allocated by default for terminal input. |
| `start\|stop\|restart [SERVICE...]` | Use existing definitions. Start dependencies first and stop services in reverse order. |
| `down [-v] [--remove-orphans]` | Stop and remove declared containers and unused project networks. Keep named volumes by default. `-v` also removes unreferenced project volumes. |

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
  list. Service variables override environment files. Interpolation uses
  the shell first and then a single-line `.env` next to the Compose file.
  Use `$NAME`, `${NAME:-fallback}`, `${NAME:?required}` and `$$` for a literal
  dollar sign. The file does not automatically populate the container.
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
