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
| [Inspect activity](operations.md) | `logs`, `top`, `stats`, `healthcheck run`, `events`, `system info`, `system df`, `system prune`, `generate systemd`, `version` |
| [Manage images](images.md) | `login`, `logout`, `pull`, `images`, `tag`, `history`, `image inspect`, `push`, `copy`, `sync`, `list-tags`, `image delete`, `image keygen`, `sign`, `verify`, `rmi`, `gc`, `save`, `load`, `import`, `manifest create`, `add`, `remove`, `inspect`, `push` |
| [Move files](filesystems.md) | `cp`, `diff`, `mount`, `unmount` (`umount`), `commit`, `export` |
| [Keep data](usage.md) | `volume create`, `ls`, `inspect`, `rm`, `prune` |
| [Connect containers](networks.md) | `port`, `network create`, `ls`, `inspect`, `connect`, `disconnect`, `rm`, `prune` |
| [Build](build.md) | `build`, `from`, `builder from`, `copy`, `add`, `run`, `config`, `ls`, `du`, `prune` |
| [Compose](compose.md) | `compose config`, `pull`, `build`, `up`, `ps`, `logs`, `exec`, `stop`, `start`, `restart`, `down` |

Use `zctr container ls` for `zctr ps` and `zctr image ls` for `zctr images`.
`container` accepts the lifecycle commands above. `image rm` removes a
reference, `image prune` collects unused image data. `image inspect`
addresses images, while `inspect` and `container inspect` address containers.

## Defaults

`zctr config path` prints the selected file. The path precedence is
`--config FILE`, `ZCTR_CONFIG`, `$XDG_CONFIG_HOME/zctr/config.json`.
Without an absolute XDG config home, the last path is
`$HOME/.config/zctr/config.json`. The default file is optional. An explicit
path must exist. Use a regular file owned by the current user, without
group or other write permission. Mode 0600 is recommended. The maximum
size is 128 KiB. Unknown keys and duplicate keys fail validation.

`zctr config show` validates the file and prints effective defaults with
environment values redacted. An example for offline work follows.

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
kept. Supply environment files as regular files. Other explicit runtime
options override the file. Existing definitions keep their resolved
settings. `exec` starts from the saved environment and accepts its own
overrides. Build and Compose have their own configuration. See
[registry settings](images.md) for authentication. Keep secrets out of
command arguments, recipes and shared files.

## Scripts and output

```sh
zctr ps -a --filter name=web --sort=-created --json
zctr container ls --filter=status=stopped -q
zctr images --sort=-size --filter=name=alpine
zctr volume ls --filter=dangling=true --json
zctr --diagnostics=json inspect web
zctr --debug version --json
```

Use `--json` to get an array from each list and `-q` to get only IDs,
image digests or volume names. Repeat `--filter` to require all matches.
Names and image references use case-sensitive substring matching. IDs
and digests use prefixes. Other values use exact matches. Sorts are
ascending by default. Prefix a field with `-` to reverse it.

| List | Filters | Sort fields |
| --- | --- | --- |
| `ps` | `id`, `name`, `image`, `status` | `id`, `name`, `image`, `status`, `created` |
| `images` | `name`, `digest` | `name`, `digest`, `size`, `layers` |
| `volume ls` | `name`, `dangling=true` or `false` | `name`, `references` |

`ps` shows active containers unless `-a` or a status filter is present.
The original table groups a manual stop under `exited`. JSON and status
filters distinguish `created`, `starting`, `running`, `paused`,
`restarting`, `stopped` and `exited`.

Global `--quiet` suppresses engine pull and build progress and selects
identifier output in the lists above. Program output remains visible.
`--debug` reports the public command, execution phase and elapsed time
without printing arguments. `--diagnostics=json` writes the final engine
error as a JSON object on the last line of stderr. Earlier progress,
runtime messages and application stderr may still be text.
`version --json` includes the architecture, compiler version and build mode.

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
