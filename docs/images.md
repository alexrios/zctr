# Image distribution

zctr implements the [OCI Distribution API](https://github.com/opencontainers/distribution-spec/blob/main/spec.md)
for public and private images. A pull checks each digest and size before
publishing the local name. Use HTTPS and a trusted registry. Digest matches
alone do not identify the publisher.

```sh
zctr pull alpine
zctr pull -q --platform linux/arm64 --policy ./policy.json alpine
zctr image inspect alpine
zctr history --json alpine
zctr tag alpine local/base:v1
zctr save -o arm64.tar alpine
zctr pull alpine
```

`pull [-q|--quiet] [--json] [--platform OS/ARCH] [--policy FILE] [docker://]IMAGE`
prints the pinned `host/repository@sha256:...` reference (or `{reference, digest, platform}`
with `--json`; place `-q`/`--quiet` before `pull` or immediately after `pull`).
`push [--format oci|docker] [--platform OS/ARCH] [--json] IMAGE`
publishes a local single-platform image or multi-platform manifest list under
its tag. Passing `--platform` to a multi-platform pull assigns the local tag
to that foreign manifest; tag the previous image first to keep both, and pull
without `--platform` to restore the native tag. Foreign images can be stored,
inspected and transferred, while execution requires a matching Linux
architecture (no automatic binfmt/QEMU setup).

Local `zctr image inspect [--platform OS/ARCH] IMAGE` emits lowercase JSON
keys (`reference`, `digest`, `manifest_digest`, `config_digest`, `platform`,
`created`, `config`, `environment_keys`, `layers`, `diff_ids`), whereas
remote inspection (`--remote` or `docker://IMAGE`) replaces `created` with
`Created` and adds Skopeo-compatible capitalized fields (`Name`, `Digest`,
`Architecture`, `Os`, `Labels`). Passing `-f`/`--format` (cannot be combined
with `--remote`, `--raw`, `--config` or `--platform`) or invoking via the `docker` shim emits Docker-shaped array
output (`Id`, `RepoTags`, `RepoDigests`). Both modes redact `config.Env` values to key names
in `environment_keys`. Passing `image inspect --config` prints the raw OCI
or Docker configuration JSON blob unredacted, **including full `Env` values**.
Published image history, command lines and labels are public metadata, so
keep secrets out of them.

## Local catalog and garbage collection

```sh
zctr images
zctr tag alpine:latest local/alpine:pinned
zctr rmi alpine:latest
zctr builder prune -f
zctr gc --dry-run
zctr gc
```

Local image storage lives in `$XDG_CACHE_HOME/zctr` (or `$HOME/.cache/zctr`
when `XDG_CACHE_HOME` is unset).

- `images [-q|--json|--format=json] [--filter name=PAT|digest=PAT] [--sort name|digest|layers|size]`
  (alias `image ls`) lists each cached reference with its full digest, layer
  count and compressed layer bytes. Shared layers are counted in each row;
  use `gc --dry-run` to measure reclaimable bytes.
- `tag IMAGE NEW_NAME` (alias `image tag`) records an additional local tag
  for an existing cached image or manifest list.
- `rmi [-f|--force] IMAGE [IMAGE...]` (alias `image rm`) deletes one or more
  local references (up to 128, supporting `--` before positional arguments) by
  tag, `repository@sha256:...` pin, unique `sha256:...` digest
  (`AmbiguousImageDigest` if multiple references share that digest unless
  `-f`/`--force` is passed to remove all matching references), or legacy
  `ref@<hash>`. Tags and digest pins (`refs/*`) are independent: pulling or
  running by `@sha256:...` records a separate pin that survives removing a tag.
- `gc [--dry-run]` (alias `image prune`) acquires an exclusive cache lock and
  removes unreachable blobs, unpacked layers, interrupted `.part` downloads,
  `.partial` staging directories and expired container leases.

`gc` (and `zctr system prune`) retains every object reachable from:

1. Any local tag or untagged digest pin in `refs/*`.
2. Any saved container definition or active container lease (`leases/*`,
   re-checking live runtime state if a supervisor exited early).
3. Any cached build step in `build-v1` — run `zctr builder prune` first to
   release intermediate build layers before running `gc`.
4. For multi-platform image indexes, **all cached member manifests, configs,
   layer blobs and unpacked `layers/v1` DiffIDs** present in the store, not
   only the host architecture.

Caches created before commit `c96e563` display unmigrated tags as `ref@<hash>`
until resolved again (`rmi` accepts either form) and have no `refs/*` record
for older digest-only pulls; finish runs from older binaries and re-pull
needed `repository@sha256:...` pins before running `gc`.

On first container start or filesystem inspection, each missing layer is
extracted once into `layers/v1/<hex-DiffID>/rootfs` (keyed by the SHA-256
DiffID of the uncompressed tar), converting OCI `.wh.` whiteouts into
`user.overlay.*` extended attributes and publishing by atomic rename. Plain,
gzip and zstd tar layers are supported, restoring regular files, directories,
symlinks, intra-layer hard links to earlier regular files, and `user.*`
extended attributes (excluding `user.overlay.*`) while rejecting device nodes,
parent/symlink path traversal (`UnsafeLayerPath`) and stripping setuid/setgid
bits. If `InvalidLayerCache` is reported, stop containers using the cache and
remove the affected `layers/v1/<hex>` directory (or `layers/v1` entirely);
the next run rebuilds it from cached blobs even with `--pull=never`.

OCI Image Spec v1.1 behavior enforced during pull, load, push, inspect, GC and
container start:

- **Inline `Descriptor.data`:** embedded RFC 4648 base64 payloads on config,
  manifest and layer descriptors are decoded, checked against exact `size` and
  `digest` before use (rejecting malformed base64 or mismatches even when a
  cached blob exists), and materialized into `blobs/sha256` when absent from
  a layout or registry.
- **Nested image indexes and unknown descriptor types:** multi-level
  `application/vnd.oci.image.index.v1+json` (and Docker manifest list) indexes
  are resolved recursively up to depth `4` across pull, layout load, inspect,
  copy, catalog listing and `gc`. Unknown descriptor `mediaType` entries in
  `index.json` or nested indexes are ignored without error (a single runnable
  image/index alongside auxiliary descriptors loads without requiring a tag,
  while two or more untagged platform-less runnable manifests still return
  `TagRequired`).
- **Non-distributable layers:** `application/vnd.oci.image.layer.nondistributable.v1.tar`,
  `+gzip`, `+zstd` and `application/vnd.docker.image.rootfs.foreign.diff.tar.gzip`
  layers are pulled and extracted normally, preserve their non-distributable
  status during format conversion, and are skipped when uploading blobs to a
  registry on `push`, `manifest push` and `copy`.
- **OCI runtime conversion:** container `config.json` `annotations` are
  populated from image config metadata (`org.opencontainers.image.os`,
  `architecture`, `variant`, `os.version`, `os.features`, `author`, `created`,
  `stopSignal` and `exposedPorts`), overridden in order by `Config.Labels` and
  CLI `--label`. Manifest and index `annotations` are not copied into runtime
  `config.json`, and `zctr inspect` `labels` keeps only `Config.Labels` and
  CLI `--label`. Built-in default `PATH` is added only when `Config.Env` does
  not define `PATH`, and automatic `/etc/group` `additionalGids` lookup is
  skipped when `Config.User` specifies a numeric UID or an explicit group.

Per-image and archive limits enforced during pull, build, load and import:

- At most **128 layers** per image (`TooManyLayers`) and **4 MiB** per
  manifest or config JSON document (`ContentTooLarge`).
- At most **2 GiB** of compressed/stored layer data per image or single
  layer (`ImageTooLarge` / `ContentTooLarge`), plus one temporary uncompressed
  tar file in `blobs/sha256` per concurrent compressed-layer writer.
- At most **4 GiB** of uncompressed tar data and **500,000** tar entries per
  layer (`ContentTooLarge` / `TooManyEntries`).
- At most **4 GiB** and **4,096** outer tar entries when reading `load`,
  `import`, `oci-archive:` or `docker-archive:` archives
  (`ExpectedTarFile` / `ContentTooLarge` / `TooManyEntries`).

## Authentication

```sh
zctr login -u USER --password-stdin registry.example.org < /path/to/private-input
zctr tag local/base:v1 registry.example.org/team/base:v1
zctr push registry.example.org/team/base:v1
zctr logout registry.example.org
```

The push command writes to the registry named by the tag. It checks for
each blob, uploads missing content and publishes the selected manifest last.
Retry an interrupted push to reuse completed uploads. On pull, a matching
partial file allows an HTTP Range request. If the server returns a complete
object, zctr restarts that download. It hashes the entire result before
publication. `gc` can remove abandoned partial transfers.

The default registry is Docker Hub. A private `$XDG_CONFIG_HOME/zctr`
directory (or `$HOME/.config/zctr` when `XDG_CONFIG_HOME` is unset) holds
registry settings. Set mode 0700.
Without a helper, a successful login saves the username and password in
a per-registry **plaintext** file with mode 0600. Logout deletes the entry.
No credentials are read from another engine's configuration.

Optional `registries.json` is a JSON array. A helper suffix selects a
trusted executable on PATH using the
[Docker credential protocol](https://docs.docker.com/reference/cli/docker/login/#credential-helper-protocol).
For example, the first entry selects `docker-credential-pass`. Configure
the helper and its backing store separately.

```json
[
  {"host":"registry.example.org","helper":"pass","token_host":"auth.example.org"},
  {"host":"127.0.0.1:5000","http":true}
]
```

Only literal 127.0.0.1 with a port permits HTTP. Basic and bearer
challenges are supported. zctr renews bearer authorization on a 401 once
per request. Registry credentials go to the same origin, Docker Hub's
authentication service for Docker Hub, or the exact HTTPS token host
configured for that registry. The client drops authorization on download
redirects and rejects a different upload origin.

## Save, load and import

```sh
zctr save -o alpine.tar alpine
zctr save --format oci-dir -o alpine-layout alpine
zctr save --format docker -o docker.tar alpine
zctr load -i alpine.tar --name restored:latest
zctr load -i alpine-layout
zctr load < docker.tar
zctr import rootfs.tar local/rootfs:latest
```

`save [-o|--output PATH] [--format oci|oci-dir|docker] [--platform linux/ARCH] IMAGE`
writes an [OCI image layout](https://github.com/opencontainers/image-spec/blob/main/image-layout.md)
tar archive by default (`--format oci`). `save --format oci-dir -o DIR`
requires a **new** destination directory (staged and renamed atomically);
use `zctr copy ... oci:DIR[:TAG]` instead to merge or update tags inside an
existing OCI layout. OCI layouts and OCI tar archives preserve multi-platform
image indexes when all member manifests are cached and `--platform` is
omitted. `--format docker` writes `manifest.json` (with normalized Docker
`RepoTags`), `repositories`, a config JSON and uncompressed layer tars for a
single image. The `docker save` shim defaults to `--format=docker` unless
`--format` is specified.

`load [-i|--input PATH] [--name IMAGE] [--platform linux/ARCH] [PATH]` and
`import [-i|--input PATH] [--platform linux/ARCH] TAR IMAGE` validate all
archive paths, descriptors and layer digests before assigning a tag (`4 GiB`
and `4,096` outer entries max), and do **not** evaluate `policy.json`.
`import` wraps a flat root filesystem tar (plain, gzip or zstd) with `/bin/sh`
and a default `PATH`. Use `-` for stdin or stdout; tar output to a terminal is
refused (`RefuseBinaryTerminal`).

## Multi-platform manifests

```sh
zctr manifest create registry.example.org/team/app:v1 \
  local/app:amd64 local/app:arm64
zctr manifest add --os linux --arch arm64 --variant v8 \
  registry.example.org/team/app:v1 local/app:arm64
zctr manifest inspect registry.example.org/team/app:v1
zctr manifest push --format oci registry.example.org/team/app:v1
```

- `manifest create LIST [IMAGE...]` creates a local OCI image index under
  `LIST` (a tag is required) containing up to **128** member descriptors
  (`TooManyManifests` above 128).
- `manifest add [--os linux] [--arch ARCH] [--variant VARIANT] LIST IMAGE`
  appends a local image (or members of another local index) to `LIST`,
  replacing any existing entry with the same digest or `os`/`architecture`/`variant`.
- `manifest remove LIST DIGEST` (alias `manifest rm`) removes one `sha256:...`
  member descriptor from `LIST` (`ManifestEntryNotFound` if absent).
- `manifest inspect [--remote] [--json] [docker://]LIST` prints the raw local
  or remote index/manifest JSON without downloading layers.
- `manifest push [--format oci|docker] [--json] LIST [DESTINATION]` uploads
  missing member blobs, configs and manifests, then publishes the OCI index
  (`oci`, default) or Docker v2 manifest list (`docker`) to `DESTINATION`
  (defaulting to `LIST`).

## Remote operations, transport copy and trust policy (Skopeo parity)

Workflows in this section are verified against **Skopeo 1.13.3**.

```sh
zctr list-tags docker://registry.example.org/team/app
zctr image inspect --remote registry.example.org/team/app:v1
zctr image inspect --raw docker://registry.example.org/team/app:v1
zctr image inspect --config --platform linux/arm64 docker://registry.example.org/team/app:v1

zctr copy --all --preserve-digests \
  docker://registry.example.org/team/app:v1 \
  oci:./app-oci:v1
zctr copy --format docker oci:./app-oci:v1 docker://127.0.0.1:5000/mirror/app:v1
zctr sync --all --src docker --dest oci registry.example.org/team/app ./mirror-dir

mkdir -m 0700 -p "$HOME/.config/containers/keys"
zctr image keygen -o "$HOME/.config/containers/keys/cosign"
zctr image sign -k "$HOME/.config/containers/keys/cosign.key" docker://127.0.0.1:5000/mirror/app:v1
zctr image verify -k "$HOME/.config/containers/keys/cosign.pub" docker://127.0.0.1:5000/mirror/app:v1
zctr copy --all --policy ./policy.json \
  docker://127.0.0.1:5000/mirror/app:v1 \
  oci-archive:./verified.tar:v1

zctr image delete --tag-only docker://127.0.0.1:5000/mirror/app:old-tag
zctr image delete docker://127.0.0.1:5000/mirror/app:v1
```

| Skopeo 1.13.3 workflow | zctr command |
| --- | --- |
| `skopeo list-tags docker://REPO` | `zctr list-tags [-q\|--quiet] [--json] [docker://]REPO` (`--json` default, `-q` for plain tags; follows RFC 5988 `Link` pagination without fetching manifests or layers) |
| `skopeo inspect [--raw\|--config] docker://IMAGE` | `zctr image inspect [--remote] [--raw] [--config] [--platform OS/ARCH] [--json] [docker://]IMAGE` (reads manifest and config JSON only; zero layer downloads) |
| `skopeo copy [--all] [--preserve-digests] [-f oci\|v2s2] SRC DEST` | `zctr copy [-a\|--all] [--preserve-digests] [-f\|--format oci\|docker\|v2s2] [--platform OS/ARCH] [--sign-key\|--sign-by-sigstore-private-key KEY] [--sign-by GPG_KEY [--gpg-homedir DIR]] [--remove-signatures] [--policy FILE] SRC DEST` |
| `skopeo sync [--all] [--scoped] -s TYPE -d TYPE SRC DEST` | `zctr sync [-a\|--all] [--scoped] [--preserve-digests] [-f\|--format oci\|docker\|v2s2] [--sign-key\|--sign-by-sigstore-private-key KEY] [--sign-by GPG_KEY [--gpg-homedir DIR]] [--remove-signatures] [--policy FILE] -s\|--src docker\|oci\|dir -d\|--dest docker\|oci\|dir SRC DEST` |
| `skopeo generate-sigstore-key` / `--sign-by-sigstore-private-key` | `zctr image keygen -o\|--output-prefix PREFIX`, `zctr image sign` and `zctr image verify` (see [Signing and policy.json](#signing-and-policyjson) for ECDSA, Fulcio/OIDC and GPG modes), or `copy`/`sync --sign-key PREFIX.key` / `--sign-by GPG_KEY` |
| `skopeo delete docker://IMAGE` | `zctr image delete [--tag-only] [docker://]IMAGE` (`--tag-only` deletes only the tag entry on registries that support tag deletion; default deletes the resolved manifest digest in that repository) |
| OCI Distribution v1.1 referrers | `zctr image referrers [--artifact-type TYPE] [--json] [docker://]IMAGE` (queries `/v2/<name>/referrers/<digest>`, follows `Link` pagination, uses `OCI-Filters-Applied` or client-side filtering, and falls back to the Referrers Tag Schema (`sha256-<hex>`) on `404`) |
| OCI Distribution v1.1 artifact attach | `zctr image attach --artifact-type TYPE [--annotation KEY=VALUE]... [docker://]IMAGE FILE[:MEDIA_TYPE]...` (uploads `{}` empty config and files, pushes manifest with `subject`, checks `OCI-Subject`, and falls back to the Referrers Tag Schema (`sha256-<hex>`) when omitted) |

### OCI Distribution v1.1 conformance

`zctr`'s registry client (`pull`, `push`, `copy`, `sync`, `list-tags`,
`image inspect --remote`, `image delete`, `image referrers`, `image attach`,
`manifest push`, signing, and remote build cache) implements the
[OCI Distribution Spec v1.1](https://github.com/opencontainers/distribution-spec):

- **Grammar & auth:** validates repository `<name>` (`[a-z0-9]+((\.|_|__|-+)[a-z0-9]+)*`)
  and `<tag>` locally before contacting registries; parses quoted commas in
  `WWW-Authenticate: Bearer` challenges and requests least-privilege scopes
  (adding the source repository's `pull` scope only on explicit cross-repo
  blob mounts).
- **Redirects, offload & warnings:** follows up to 5 HTTP redirects and
  offloaded blob `PUT` `Location` URLs (HTTPS, or loopback `127.0.0.1` only
  when `http: true` is configured) without leaking `Authorization` across
  origins. Deduplicated `Warning: 299 - "<message>"` headers print sanitized
  on stderr (suppressed by `--quiet`).
- **Uploads & mounts:** omits `Content-Type` on empty `POST /blobs/uploads/`,
  attempts cross-repository `?mount=<digest>&from=<repo>` on same-host
  `copy`/`sync` (falling back to a standard upload on `202`), supports chunked `PATCH`
  uploads when `OCI-Chunk-Min-Length` is returned, and sends best-effort
  `DELETE` session cancellation on failed uploads.
- **Media types & deletion:** strips `;...` parameters on manifest
  `Content-Type` and rejects mismatches against the manifest's `mediaType`
  (`ManifestMediaTypeMismatch`). Maps HTTP `400` and `405` on `DELETE` to
  `RegistryDeleteUnsupported`.
- **Verification:** `tests/oci_distribution.py` (included in `mise run test`
  and `mise run test-distribution`) covers all 9 client areas plus a legacy
  v1.0 Referrers Tag Schema registry. Passing `--distribution-spec DIR` also
  runs the upstream `conformance.test` binary against the built-in OCI v1.1
  reference registry.

Transport prefixes accepted by `copy` (and `docker`, `oci`, `dir` on `sync`):

- `docker://HOST[:PORT]/REPO[:TAG|@sha256:HEX]`: remote OCI/Docker v2 registry
  reference. Registry-to-registry (`docker://` to `docker://`) copies
  automatically copy existing `sha256-<hex>.sig` attachments (up to 64
  signature layers per manifest) unless `--remove-signatures`, `--sign-key` or
  `--sign-by` is specified (`--sign-key` and `--sign-by` are mutually
  exclusive).
- `containers-storage:IMAGE` (or a bare reference without a prefix on `copy`):
  addresses **`zctr`'s own local cache** in `$XDG_CACHE_HOME/zctr` (or
  `$HOME/.cache/zctr`), **not** Podman, Buildah or Skopeo `containers/storage`
  (`/var/lib/containers/storage` or `~/.local/share/containers/storage`).
  Exchange images with Podman or Buildah through `oci:`, `oci-archive:`,
  `docker-archive:` or a registry.
- `oci:PATH[:TAG]`: OCI image layout directory (`oci-layout` `1.0.0`,
  `index.json`, `blobs/sha256/*`). Creates `PATH` if absent, or merges into an
  existing OCI layout by adding or replacing the `org.opencontainers.image.ref.name`
  entry matching `TAG` while preserving other tags.
- `oci-archive:PATH[:TAG]`: tar archive containing an OCI image layout,
  optionally recording or selecting `TAG`.
- `docker-archive:PATH[:TAG]`: single-image Docker `manifest.json` tar archive
  (rejects `--all` multi-platform index copies).
- `dir:PATH`: Skopeo flat directory layout (`version` `1.1`, `manifest.json`,
  `<hex>.manifest.json` for index members, and `<hex>` blobs; no `:TAG`
  suffix). Replaces an existing `dir:` directory or empty directory atomically,
  while refusing non-empty non-`dir:` directories (`PathAlreadyExists`),
  current working directory ancestors (`InvalidHostPath`), and engine XDG
  directories (`EngineStorageWriteForbidden`).

`copy` and `sync` transfers that do not reference `containers-storage:` stage
blobs and layer verification inside a disposable `0700` directory under
`$XDG_RUNTIME_DIR/zctr` (falling back to `/tmp/zctr-runtime-<UID>` when
`XDG_RUNTIME_DIR` is unset), leaving `$XDG_CACHE_HOME/zctr` unchanged. Under
`systemd-logind`, `$XDG_RUNTIME_DIR` is a `tmpfs` (typically 10% of RAM), so
stateless transfers must fit within available `tmpfs` space. Local `dir` and
`oci` directory `sync` operations cap at **4,096** images. `--preserve-digests`
rejects any transfer that would rewrite a manifest or index digest
(`CannotPreserveDigest`).

### Signing and policy.json

`zctr` implements Cosign/Skopeo [SimpleSigning](https://github.com/containers/image/blob/main/docs/containers-signature.5.md)
registry attachments (`sha256-<manifest-hex>.sig`) with three modes (`image sign`
requires a tag reference and rejects `@sha256:` digests with `TagRequired`):

1. **ECDSA P-256 key pairs:** `zctr image sign -k|--key KEY [docker://]IMAGE`
   and `zctr image verify -k|--key PUB [docker://]IMAGE` use standard
   SubjectPublicKeyInfo (SPKI) PEM (`-----BEGIN PUBLIC KEY-----`) and
   interoperate directly with Skopeo 1.13.3 (`sigstoreSigned` `keyPath` or
   base64 `keyData`). Multi-platform indexes sign each member manifest as well
   as the top-level index so both Skopeo and `zctr` verify multi-architecture
   copies.
2. **Keyless OpenID Connect (OIDC) / Fulcio X.509 certificates (and static
   X.509 cert signing):**
   `zctr image sign [--fulcio-url URL] [--oidc-token-file FILE | --oidc-token TOKEN] [docker://]IMAGE`
   uses an ephemeral in-memory ECDSA P-256 key pair (never written to disk and
   zeroed on exit). When token flags are omitted, it reads
   `SIGSTORE_ID_TOKEN`; prefer `--oidc-token-file` or `SIGSTORE_ID_TOKEN` to
   avoid exposing tokens in process arguments. It proves possession over the
   JSON Web Token (JWT) `sub` or `email` claim to Fulcio
   (`--fulcio-url`, default `https://fulcio.sigstore.dev`, via
   `POST /api/v2/signingCert`) and attaches `dev.sigstore.cosign/certificate`
   and `dev.sigstore.cosign/chain` annotations on the `.sig` attachment layer.
   To sign with an existing key and X.509 certificate without calling Fulcio,
   pass `--key KEY --cert FILE [--cert-chain FILE]`. Verify with
   `zctr image verify (--cert-identity ID | --cert-identity-prefix PREFIX) --cert-oidc-issuer URL [--ca-roots FILE] [--cert FILE [--cert-chain FILE]] [docker://]IMAGE`.
   When `--cert` supplies a detached certificate, identity and issuer flags are
   optional; omitting `--ca-roots` loads the system CA bundle at
   `/etc/ssl/certs/ca-certificates.crt` or `/etc/pki/tls/certs/ca-bundle.crt`.
   Verification checks the X.509 chain and validity window, Subject Alternative
   Name (SAN, OID `2.5.29.17`) URI/email, and Fulcio OIDC Issuer extensions
   (v1 OID `1.3.6.1.4.1.57264.1.1` raw or v2 OID `1.3.6.1.4.1.57264.1.8` UTF-8
   string). In `policy.json`, use `sigstoreSigned.fulcio` with required
   `oidcIssuer`, optional `caPath` or base64 `caData` (mutually exclusive), and
   exactly one of `subjectURI`, `subjectEmail` or `subjectURIPrefix` (which
   prefix-matches either the SAN URI or email):
   `{"type":"sigstoreSigned","fulcio":{"caPath":"/path/ca.crt","oidcIssuer":"https://token.actions.githubusercontent.com","subjectURI":"https://github.com/org/repo/.github/workflows/ci.yml@refs/heads/main"}}`.
3. **Detached OpenPGP (GPG) signatures:**
   `zctr image sign --gpg-key ID [--gpg-homedir DIR] [docker://]IMAGE`,
   `zctr copy --sign-by ID [--gpg-homedir DIR]` and
   `zctr sync --sign-by ID [--gpg-homedir DIR]` attach an armored detached GPG
   signature (`-----BEGIN PGP SIGNATURE-----`) over the SimpleSigning payload.
   Verify with
   `zctr image verify --gpg-keyring FILE [--gpg-id FINGERPRINT] [docker://]IMAGE`
   or `policy.json` `signedBy: { keyType: "GPGKeys", keyPath | keyData, gpgIdentity? }`.
   GPG verification accepts `cosign container image signature` and
   `atomic container signature` payload types, always runs in a disposable
   `0700` `--homedir`, checks GnuPG's `--status-fd` `VALIDSIG <fingerprint>`
   line, and never reads or writes `~/.gnupg`.

Trust policy rules follow
[`containers-policy.json`](https://github.com/containers/image/blob/main/docs/containers-policy.json.5.md)
(`default` and per-transport `transports` scopes supporting
`insecureAcceptAnything`, `reject`, `sigstoreSigned` and `signedBy` with
`signedIdentity` types `matchRepoDigestOrExact`, `matchExact`,
`matchRepository`, `exactReference` and `exactRepository`).
Policy is loaded from `--policy FILE` (accepted on `pull`, `copy` and `sync`
only; `run`, `build` and `compose` read only
`$XDG_CONFIG_HOME/zctr/policy.json`) or, when present, from
`$XDG_CONFIG_HOME/zctr/policy.json` (`$HOME/.config/zctr/policy.json` when
`XDG_CONFIG_HOME` is unset):

- **Evaluated before network layer downloads** on uncached or forced
  (`--pull=always` / `--pull`) registry resolutions across `pull`, `run`,
  `create`, `from`, `build`, `builder copy --from`, `compose pull`,
  `compose build` and `compose up`, across all six transports on `copy`, and
  across `docker`, `oci` and `dir` on `sync` (`sigstoreSigned` and `signedBy`
  both require `docker://` and reject non-registry sources with
  `PolicyRejectedImage`).
- **Not evaluated on local cache hits or archive loads:** when an image is
  already complete in `$XDG_CACHE_HOME/zctr` under the default `--pull=missing`
  policy, or when ingesting local archives via `zctr load` and `zctr import`,
  `policy.json` is bypassed. Pass `--pull=always` (or set `"pull": "always"` in
  [config.json](cli.md#defaults)) to re-verify registry signatures on launch.
  `zctr copy --policy FILE oci-archive:... containers-storage:...` enforces
  `reject` and `insecureAcceptAnything` rules on local archives, but does
  **not** verify signatures on non-registry transports.

`policy.json` and key files are opened with `O_NOFOLLOW` regular-file checks
without automatic `0600` mode or UID enforcement. Store private keys in a
dedicated `0700` directory outside project build contexts/bind mounts **and**
outside `$XDG_CONFIG_HOME/zctr` (where `zctr image keygen -o` rejects writes
with `EngineStorageWriteForbidden`), such as `$HOME/.config/containers/keys`.

### Current limits

- `zctr image keygen` writes an unencrypted `0600` private key (`PREFIX.key`)
  using a `zctr`-specific PEM header (`-----BEGIN ZCTR ECDSA P256 PRIVATE KEY-----`),
  whereas `skopeo generate-sigstore-key` writes a passphrase-encrypted scrypt
  private key. Private keys do **not** interoperate between `zctr` and
  Skopeo/Cosign, while SPKI `.pub` public keys and registry `sha256-<hex>.sig`
  attachments interoperate in both directions.
- Signatures attach on `docker://` registries only. Rekor transparency-log
  inclusion proofs (Signed Certificate Timestamp, SCT verification), PKCS#11
  hardware signing, lookaside signature servers and `daemon:` / `ostree:` /
  `sif:` transports are not implemented.
- Keyless Fulcio certificates currently require ECDSA P-256 (`prime256v1`) leaf
  keys and exact or prefix SAN matching (`--cert-identity-prefix` /
  `fulcio.subjectURIPrefix`) plus exact issuer matching (no regex matching).
- GPG signing and verification both require the host `gpg` binary on `PATH`.
  Signing reads the caller's `GNUPGHOME` unless `--gpg-homedir DIR` is passed;
  verification imports the keyring into a disposable `0700` directory and
  `--gpg-id` checks case-insensitive exact or suffix match against the
  `VALIDSIG` fingerprint (empty `--gpg-id` is rejected).
- Local format conversions emit uncompressed layer tars
  (`application/vnd.oci.image.layer.v1.tar`); compressed layers from remote
  registries and Skopeo copies are preserved when `--preserve-digests` is
  used and unpacked normally on pull or load.

See the [Release checklist](release.md) for running `mise run test-registry`
and `tests/skopeo_parity.py` (with `ZCTR_FETCH_SKOPEO=1` when `skopeo` is not
installed globally).
