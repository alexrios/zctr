# Command line and configuration

Use `zctr [GLOBAL OPTIONS] COMMAND [ARG...]`. Run `zctr help` for the
command list. `zctr help compose up` and `zctr compose up --help` show
the same options without loading the project. Put engine flags before
the image, root filesystem or exec target. Later arguments, including
`--help`, belong to the command inside the container.

## Commands by task

| Task | Commands |
| --- | --- |
| [Start and manage workloads](usage.md) | `run`, `create`, `start`, `exec`, `attach`, `ps`, `inspect`, `rename`, `stop`, `restart`, `wait`, `pause`, `unpause`, `kill`, `rm` |
| [Inspect activity](operations.md) | `logs`, `top`, `stats`, `healthcheck run`, `events`, `info` (alias for `system info`), `system info`, `system df`, `system prune`, `context inspect`, `generate systemd`, `version` (`--version`) |
| [Engine API](api.md) | `api serve`, `generate systemd-socket` |
| [Docker CLI shim](#docker-cli-shim) | `generate docker-shim`, `docker` / `podman` / `nerdctl` (via `argv[0]` or `zctr <flavor>`) |
| [Manage images and signing](images.md) | `login`, `logout`, `pull`, `images`, `tag`, `history`, `image inspect`, `push`, `copy`, `sync`, `list-tags`, `image delete`, `image referrers`, `image attach`, `image keygen`, `image sign`, `image verify`, `rmi`, `gc`, `save`, `load`, `import`, `manifest create`, `manifest add`, `manifest remove` (`manifest rm`), `manifest inspect`, `manifest push` |
| [Move files](filesystems.md) | `cp`, `diff`, `mount`, `unmount` (`umount`), `commit`, `export` |
| [Keep data](usage.md#mounts-and-volumes) | `volume create`, `volume ls`, `volume inspect`, `volume rm`, `volume prune` |
| [Connect containers](networks.md) | `port`, `network create`, `network ls`, `network inspect`, `network connect`, `network disconnect`, `network rm`, `network prune` |
| [Build](build.md) | `build`, `commit`, `from`, `builder from`, `builder copy`, `builder add`, `builder run`, `builder config`, `builder ls`, `builder du`, `builder prune` |
| [Compose](compose.md) | `compose config`, `compose pull`, `compose build`, `compose up`, `compose ps`, `compose logs`, `compose exec`, `compose stop`, `compose start`, `compose restart`, `compose watch`, `compose down` |
| [Configure and complete CLI](#defaults) | `config path`, `config show`, `completion`, `help` |

`zctr container` groups 25 container and filesystem subcommands: `run`,
`create`, `start`, `ls` (alias for `ps`), `exec`, `attach`, `inspect`,
`rename`, `logs`, `port`, `stats`, `top`, `pause`, `unpause`, `restart`,
`stop`, `kill`, `wait`, `rm`, `cp`, `diff`, `commit`, `mount`, `unmount`
and `export`. `zctr image` groups 21 subcommands: 14 aliases (`ls` for
`images`, `rm` for `rmi`, `prune` for `gc`, `pull`, `push`, `tag`,
`history`, `save`, `load`, `import`, `build`, `copy`, `sync` and
`list-tags`) plus `inspect`, `delete`, `referrers`, `attach`, `keygen`,
`sign` and `verify`.
`image inspect` addresses local or remote images, while `inspect` and
`container inspect` address containers.

## Defaults

`zctr config path` prints the selected file. The path precedence is
`--config FILE`, `ZCTR_CONFIG`, `$XDG_CONFIG_HOME/zctr/config.json`.
Without an absolute XDG config home, the last path is
`$HOME/.config/zctr/config.json`. The default file is optional. An explicit
path must exist. Use a regular file owned by the current user, without
group or other write permission. Mode 0600 is recommended. The maximum
size is 128 KiB. Unknown keys and duplicate keys fail validation.

`zctr config show [--json]` validates the file and prints effective defaults
as JSON with environment values redacted. An example for offline work follows.

```json
{
  "pull": "never",
  "network": "none",
  "workdir": "/tmp",
  "hostname": "dev",
  "env": ["LANG=C.UTF-8", "MODE=local"],
  "stop_timeout": 5,
  "log_max_size": "4MiB",
  "log_max_files": 3
}
```

| Key | Default and accepted values |
| --- | --- |
| `pull` | `missing`, `always` or `never`. Default `missing`. |
| `network` | `pasta` or `none`. Default `pasta` for images and `none` for a local root. Named networks and port publishing select pasta. Host networking requires explicit `--network=host`. |
| `userns` | `auto`, `single`, `private` or `keep-id`. Default `auto`. Explicit `--userns` overrides it; `--privileged` without explicit `--userns` still selects `private`. |
| `workdir` | Absolute container path. Inherits the image working directory or `/`. |
| `hostname` | Defaults to `zctr`. Use a valid hostname up to 63 characters. |
| `env` | List of `NAME=VALUE` strings. Empty by default. |
| `stop_timeout` | Seconds from 0 to 65535. Default 3. |
| `log_max_size` | Detached file size, default 10 MiB. Accepts bytes or a size such as `512KiB`. |
| `log_max_files` | Retained file count from 1 to 32. Default 3. |

These settings apply to `run` and `create`. Environment values are applied
in order, with later sources overriding earlier values.

1. Image environment
2. Configuration file
3. Each `--env-file` in argument order
4. Each `-e` or `--env` in argument order

A bare variable name in an environment file or `-e` inherits it from the
calling environment or removes it if absent. An explicit empty value is
kept. Each `--env-file` must be a regular non-symlink file up to 1 MiB;
leading spaces and tabs and trailing `\r` are stripped, and blank or `#`
lines are skipped. If the image sets no `Env`, `zctr` defaults to
`PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`, and `-t` (`--tty`)
sets `TERM=xterm` before `--env-file` and `-e` overrides when `TERM` is
unset. Other explicit runtime options override `config.json`. Existing
definitions keep their resolved settings, and `exec` starts from that saved
environment. Build and Compose have their own configuration. See
[authentication](images.md#authentication) for registry credentials and
[signing and policy.json](images.md#signing-and-policyjson) for trust policy
(evaluated on uncached `missing` pulls, `always` pulls, `copy` and `sync`).
Keep secrets out of command arguments, recipes and shared files.

## Scripts and output

```sh
zctr ps -a -f name=web --sort=-created --json
zctr container ls --filter=status=stopped -q
zctr ps -aq
zctr images --sort=-size --filter=name=alpine --format=json
zctr volume ls --filter=dangling=true --json
zctr --diagnostics=json inspect web
zctr --debug version --json
```

Use `--json` (or `--format=json` on `ps`, `images` and `volume ls`) for a
JSON array and `-q` (`--quiet`) for IDs, image digests or names (`-aq` or
`-qa` combines `--all` and `--quiet` on `ps`). Repeat `-f` or `--filter`
(up to 32 filters) to require all matches. Names and image references use
case-sensitive substring matching. IDs and digests use prefixes.
`label=KEY` matches label presence and `label=KEY=VALUE` matches exact pairs
(set with `-l` / `--label` on `run` and `create`; bare `KEY` stores `""`).
Other values use exact matches. Sorts are ascending by default; prefix a field
with `-` to reverse it.

| List | Filters | Sort fields |
| --- | --- | --- |
| `ps` | `id`, `name`, `image`, `label`, `status` | `id`, `name`, `image`, `status`, `created` |
| `images` | `name`, `digest` | `name`, `digest`, `size`, `layers` |
| `volume ls` | `name`, `dangling=true` or `false` | `name`, `references` |
| `network ls` | `name` (`^`/`$` anchors), `driver=bridge\|zctr`, `label=KEY[=VALUE]` | — |

`ps` shows active containers unless `-a` (`--all`) or a `status` filter is
present. In the human-readable table, a manual `stop` is grouped under
`exited` only when no `--filter` is passed; passing any `--filter` or
`--json` distinguishes `created`, `starting`, `running`, `paused`,
`restarting`, `stopped` and `exited`. On `ps`, `-f` is **only** `--filter` (use
`--format` for formatting). On `network ls`, `-f name=PAT`, `-f driver=DRV` or `-f label=KEY[=VALUE]`
selects `--filter`, while `--format` or `-f` with a template/format selects
output formatting.

Global `-q` (`--quiet`) sets `ZCTR_QUIET=1`, suppresses pull and build
progress, and selects identifier-only output in `ps`, `images`,
`volume ls`, `network ls` and `list-tags` (unless `-q`/`--quiet`, `--json`,
`--format`, or `--format=...` is already given). `ZCTR_QUIET=1` in the calling
environment has the same effect on progress and `list-tags`. `--debug` reports
the public command, execution phase and elapsed time without printing arguments.
`--diagnostics=text` (default) or `--diagnostics=json` selects error
formatting; `json` writes the final engine error as a JSON object on the last
line of stderr while earlier progress, runtime messages and application stderr
remain text. `version --json` includes the architecture, compiler version and
build mode; `version --short` prints `zctr version <version>`. `version` also
accepts `-f`/`--format` with `json`, `{{json .}}`, `{{ json . }}` or Go
templates (exposing `Client` and `Server` objects with `Version`, `ApiVersion`,
`APIVersion`, `Os` and `Arch`).

`info` (alias for `system info`) accepts `--json` and `-f`/`--format` with
`json`, `{{json .}}`, `{{ json . }}` or Go templates. Its JSON output merges
native fields with Docker/nerdctl (`CgroupVersion`, `CgroupDriver`, `Driver`,
`SecurityOptions`, `MemoryLimit`, `PidsLimit`, `CPUShares`, `CPUSet`) and
Podman (`host.cgroupVersion`, `host.cgroupControllers`,
`host.security.rootless`) fields. `SecurityOptions` reports
`name=seccomp,profile=default`, `name=userns`, `name=rootless` and
`name=cgroupns` (`name=seccomp,profile=default` represents `zctr`'s fixed
seccomp denylist, not Docker's allowlist).

A bounded, zero-recursion Go `text/template` subset is supported via `--format`
(and `-f` except on `ps`) on `version`, `info`, `ps`, `inspect`,
`image inspect` (without `--platform`), `network ls`, `network inspect` and
`context inspect`:

- Field traversal (`.ID`, `.Config.Labels`, `.Host.CgroupVersion`; `HostIP`/`HostIp` aliased)
- Builtins: `json`, `index`, `printf`, `len`, `eq`, `ne`, `not`, `and`, `or`, `:=` assignment, and `.Label "KEY"` on `ps` rows
- Control flow: `{{range ...}}...{{end}}`, `{{with ...}}...{{end}}`, `{{if ...}}...{{else}}...{{end}}`

Native `zctr inspect`, `zctr image inspect`, `zctr network inspect` and
`zctr ps --json` preserve their native JSON schemas. For `inspect`, the
Docker-compatible array view activates when invoked via the `docker` shim
(`basename(argv[0]) == "docker"` or `zctr docker ...`), when **any**
`--format`/`-f` argument is passed, when `--type=image` is passed, **or** when
multiple targets are passed (`zctr inspect A B`). For `image inspect` and
`network inspect`, it activates via the `docker` shim or any `--format`/`-f`
argument (for `image inspect`, `-f`/`--format` cannot be combined with
`--remote`, `--raw`, `--config` or `--platform`; `podman`/`nerdctl`
invocations keep native schemas on single-target container `inspect`).

## `docker` CLI shim

Invoking `zctr docker ...`, `zctr podman ...`, `zctr nerdctl ...` or symlinking
`zctr` as `docker`, `podman` or `nerdctl` on `PATH` (or installing the script
printed to stdout by `zctr generate docker-shim`, e.g.
`zctr generate docker-shim > ~/.local/bin/docker && chmod +x ~/.local/bin/docker`,
or `scripts/docker-shim.sh`) translates common CLI idioms directly to native
`zctr` commands without a daemon:

- `docker build` / `docker buildx build` / `docker builder build`: maps to
  `build` (drops `--load` and `--progress`; maps `--pull=true` to
  `--pull=always` and `--pull=false` to `--pull=missing`; `--push` requires
  `-t`/`--tag` and runs `push` for the last `-t` tag after a successful build).
- `docker -v` / `docker --version` / `nerdctl --version`: maps to `version`.
  `podman -v` / `podman --version`: maps to `version --short`.
- `docker info` / `docker version` (and `podman`/`nerdctl` equivalents): maps
  `-f`/`--format` values matching `json` / `{{json .}}` / `{{ json . }}` to
  `--json`, returning the merged `system info --json` / `version --json` object;
  other `-f`/`--format` templates on `info` and `version` are forwarded
  directly. Unrecognized flags on `version` are ignored; unrecognized flags on
  `info` are forwarded.
- `docker inspect` / `docker inspect --type=image` / `docker image inspect`:
  returns Docker-shaped JSON arrays (`Id`, `Name`, `Created`, `State`,
  `Config.Labels`, `Labels`, `HostConfig`, `NetworkSettings.Ports`,
  `NetworkSettings.Networks` for containers; `Id`, `RepoTags`, `RepoDigests`,
  `Config` with `Env`/`Cmd`/`Entrypoint`/`WorkingDir`/`User`/`Labels`/
  `ExposedPorts` for images). Only the `docker` flavor (not `podman`/`nerdctl`)
  enables these array views automatically without `--format`.
- `docker network inspect`: returns a Docker array and synthesizes a virtual
  `bridge` entry with default MTU `"1500"`. (Native `network create` accepts
  `-d`/`--driver`, `-o`/`--opt`, `--label`, and validated `--subnet`/`--gateway`;
  native `network ls` accepts `--filter` including `label=KEY[=VALUE]`; see
  [Named networks](networks.md).)
- `context inspect` (also available natively as `zctr context inspect`):
  returns Docker context metadata pointing to `unix:///var/run/docker.sock`.
- `docker save`: defaults to `--format=docker` (emitting `manifest.json` and
  `repositories`) unless `--format` is passed explicitly.
- `docker run` / `docker create`: translates `--userns=host` to
  `--userns=private` (preserving rootless operation) and `--init` /
  `--init=true` to `--init=false` (native `zctr run --init=true` still returns
  `InitUnsupported`). Native flags `--privileged`, `--security-opt` (including
  `no-new-privileges`, `no-new-privileges=true`, and `no-new-privileges:true`),
  `--cgroupns`, `--sysctl`, `--device`, `--init=false`, `--net` and `rm -f -v`
  (`-fv`/`-vf`) pass through unchanged; see
  [Containers and storage](usage.md#system-containers-dind-and-rootless-kind).
- `rmi [-f|--force] IMAGE [IMAGE...]` (and `image rm`): removes one or more
  local references (up to 128); `-f`/`--force` removes all references matching
  a `sha256:` digest instead of failing with `AmbiguousImageDigest`.
- Strips `--context NAME` (and `--context=NAME`), rewrites `-D` to `--debug`,
  accepts `-H unix:///var/run/docker.sock` (rejects any other `-H`/`--host`
  value, including other `unix://` paths), and passes through container, image,
  volume, network, compose and manifest subcommands.

## Internal helper entry points (unstable)

`zctr` ships as a single binary and re-execs `/proc/self/exe` using private
`__*` command names. These entry points are **not** part of the public CLI,
are omitted from `zctr help`, and may change or be removed without notice:

| Helper | Purpose |
| --- | --- |
| `__runtime`, `__watch` | Container launch shim and detached subreaper (`zctr-watch`) |
| `__exec`, `__pasta`, `__links` | Exec shim, `pasta` launcher and named-network TUN switch |
| `__health`, `__unit` | Health probe monitor (`zctr-health`) and systemd user-unit helper |
| `__build-layer`, `__work-copy`, `__fs` | Build layer packer, working-container copy and filesystem helper |
| `__clean`, `__clean-volume`, `__map` | User-namespace cleanup and subordinate ID mapper |
| `__oci` | **Unstable internal OCI test adapter** used by `mise run test-oci` (`tests/oci_conformance.py`). Skips the engine's normal `files.private` `0700` checks and `EngineStorageWriteForbidden` validation on `--pid-file`/`--console-socket`; do not use it as a public runtime interface. |

## Exit codes

A successful engine operation returns 0. Engine errors return 125.
Foreground workloads and exec sessions propagate their command's exit
code, including 125 if the command itself returns it. A failing manual
health check returns 1. `wait` prints the workload's exit code on stdout.

## Shell completion

Load the script for the current shell. These commands affect that session.

```sh
# Bash
source <(zctr completion bash)

# Zsh after compinit
source <(zctr completion zsh)

# Fish
zctr completion fish | source
```
