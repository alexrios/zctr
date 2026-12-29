# Working with a container filesystem

Use an image-backed container. Directories supplied through `--rootfs` stay
under host control and do not support these commands.

```sh
zctr create --name demo alpine sh -c 'echo changed >/etc/example'
zctr cp ./input.txt demo:/tmp/input.txt
zctr start -a demo
zctr diff demo
zctr cp demo:/etc/example ./output.txt
zctr commit demo local/demo:changed
zctr export -o demo.tar demo
zctr import demo.tar local/demo:flat
zctr rm demo
```

- `cp [-a|--archive]` takes one host path and one `CONTAINER:PATH` (up to
  **16 GiB** total, **500,000** entries and directory depth **128**;
  `ContentTooLarge`, `TooManyEntries` or `TreeTooDeep` when exceeded). Paths
  inside the container start at its root; existing directories receive the
  basename and parent directories must exist. Regular files are replaced
  atomically, while directory copies can be partial on error. Permissions
  strip special bits; `-a`/`--archive` preserves mapped UID/GID ownership
  (failing if subordinate IDs are unavailable). Extracting to the host refuses
  engine XDG paths (`EngineStorageWriteForbidden`), whereas host source paths
  on `zctr cp HOST_PATH CONTAINER:PATH` reject `/` (`HostRootForbidden`) but
  are not checked against engine XDG directories (unlike `-v`, `build` and
  `builder copy`).
- A live copy requires access to the verified process root. Stop the
  container first if the kernel denies access. Copies do not follow
  links, accept absolute or parent-relative link targets (`UnsafeLinkTarget`),
  or descend into live mounts (`MountedPath`). Use `exec` to read a mounted
  volume. A stopped view contains the image and private changes only.
- `diff [--json]` lists additions (A), copy-ups (C) and deletions (D).
  Metadata changes and ownership initialization can also cause copy-ups.
  JSON mode writes one record per change.
- `commit [-f|--format oci|docker] [--squash] [--rm] [--author NAME] CONTAINER [IMAGE]`
  writes the private changes as a new OCI or Docker v2 schema 2 layer (or
  a single flattened layer with `--squash`), applying any metadata set
  through `zctr builder config` and enforcing the standard
  [image layer ceilings](images.md#local-catalog-and-garbage-collection)
  (`2 GiB` stored / `4 GiB` uncompressed; tar packing capped at `1 GiB`). `--rm`
  removes the stopped
  container after publication. The default tag is `local/snapshot:<short-id>`.
  Runtime environment overrides and mounted volumes are excluded. Files
  written by applications can contain secrets; inspect changes before
  distributing a snapshot.
- `export [-o|--output FILE] CONTAINER` flattens the merged tree (up to
  `1 GiB`, `ContentTooLarge`) into a tar stream without image configuration.
  Omitting `-o` (or passing `-o -`) writes to stdout and refuses a terminal
  (`RefuseBinaryTerminal`). `save` preserves the image and its layers.
  Snapshots preserve `user.*` extended attributes (except `user.overlay.*`)
  and hard links, strip setuid and setgid, and normalize modification times.
  Unsupported file types and reserved `.wh.` whiteout names fail the operation.

Stop the container before `diff`, `commit`, `export` or `mount`. These
operations take an exclusive filesystem lock (`FilesystemBusy`), and an active
mount blocks start and removal until `unmount` (`umount`) or timeout expiry.
`zctr mount` prints `/proc/<pid>/root/.../merged` owned by a short-lived
helper process in a private mount namespace. **Warning:** because host
programs traverse that path from the host mount namespace, **absolute symlinks
inside the container filesystem resolve against the host `/` when followed by
host tools** (`cp -L`, `tar -h`, editors, `realpath`). Use non-dereferencing
flags (`ls -la`, `cp -P`) on the host or run commands inside the container
namespace with `zctr builder run`.

```sh
root=$(zctr mount --timeout 60 demo)
ls -la "$root"
zctr unmount demo
```

The timeout defaults to 900 seconds and accepts 1 to 86400 seconds.
Changes through a writable mount persist. A read-only container has a
read-only view. No mount is installed in the host mount namespace.
