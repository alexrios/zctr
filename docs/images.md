# Image distribution

zctr implements the [OCI Distribution API](https://github.com/opencontainers/distribution-spec/blob/main/spec.md)
for public and private images. A pull checks each digest and size before
publishing the local name. Use HTTPS and a trusted registry. Digest matches
alone do not identify the publisher.

```sh
zctr pull alpine
zctr image inspect alpine
zctr history --json alpine
zctr tag alpine local/base:v1
zctr pull --platform linux/arm64 alpine
zctr save -o arm64.tar alpine
zctr pull alpine
```

The selected foreign manifest takes the local tag. Tag the previous image
first to keep both. A native pull restores the native tag. Foreign images
can be stored, inspected and transferred. Execution requires a matching
Linux architecture. The CLI does not configure emulation. Image inspection
shows environment keys. Published image history, command lines and labels
are public image metadata, so keep credentials out of them.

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
directory, or `~/.config/zctr`, holds registry settings. Set mode 0700.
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

The default tar contains an [OCI image layout](https://github.com/opencontainers/image-spec/blob/main/image-layout.md).
An OCI directory must be new. OCI layouts and OCI tar archives preserve
multi-platform image indexes when the referenced image is a manifest list.
The Docker format uses manifest.json, a configuration JSON and uncompressed
layer tars for a single image per archive. Save and load preserve image
settings. Import treats a tar as a flat filesystem and supplies a default
shell command. All paths, file types, descriptors and layers are checked
before assigning a tag. Use `-` for stdin or stdout. Tar output to a
terminal is refused.

## Remote operations, transport copy and trust policy (Skopeo parity)

Workflows in this section are verified against **Skopeo 1.13.3**.

```sh
zctr list-tags docker://registry.example.org/team/app
zctr image inspect --remote registry.example.org/team/app:v1
zctr image inspect --raw docker://registry.example.org/team/app:v1
zctr image inspect --config --platform linux/arm64 docker://registry.example.org/team/app:v1

zctr copy --all --preserve-digests \
  docker://registry.example.org/team/app:v1 \
  oci:./app-oci
zctr copy --format docker oci:./app-oci docker://127.0.0.1:5000/mirror/app:v1
zctr sync --all --src docker --dest oci registry.example.org/team/app ./mirror-dir

zctr image keygen -o ./cosign-key
zctr image sign --key ./cosign-key.key docker://127.0.0.1:5000/mirror/app:v1
zctr image verify --key ./cosign-key.pub docker://127.0.0.1:5000/mirror/app:v1
zctr copy --all --policy ./policy.json \
  docker://127.0.0.1:5000/mirror/app:v1 \
  oci-archive:./verified.tar

zctr image delete --tag-only docker://127.0.0.1:5000/mirror/app:old-tag
zctr image delete docker://127.0.0.1:5000/mirror/app:v1
```

| Skopeo 1.13.3 workflow | zctr command |
| --- | --- |
| `skopeo list-tags docker://REPO` | `zctr list-tags [docker://]REPO` (`--json` default, `-q` for plain tags; follows RFC 5988 `Link` pagination without fetching manifests or layers) |
| `skopeo inspect [--raw\|--config] docker://IMAGE` | `zctr image inspect [--remote] [--raw] [--config] [--platform OS/ARCH] [docker://]IMAGE` (reads manifest and config JSON only; zero layer downloads) |
| `skopeo copy [--all] [--preserve-digests] [-f oci\|v2s2] SRC DEST` | `zctr copy [-a\|--all] [--preserve-digests] [--format oci\|docker] [--platform OS/ARCH] [--sign-key KEY] [--remove-signatures] [--policy FILE] SRC DEST` |
| `skopeo sync [--all] [--scoped] -s TYPE -d TYPE SRC DEST` | `zctr sync [-a\|--all] [--scoped] [--preserve-digests] [--format oci\|docker] [--sign-key KEY] [--policy FILE] --src docker\|oci\|dir --dest docker\|oci\|dir SRC DEST` |
| `skopeo generate-sigstore-key` / `--sign-by-sigstore-private-key` | `zctr image keygen -o PREFIX`, `zctr image sign --key PREFIX.key`, `zctr image verify --key PREFIX.pub`, or `zctr copy --sign-key PREFIX.key` |
| `skopeo delete docker://IMAGE` | `zctr image delete [--tag-only] [docker://]IMAGE` (`--tag-only` deletes only the tag entry on registries that support tag deletion; default deletes the resolved manifest digest in that repository) |

Supported transport prefixes on `copy` are `docker://`, `oci:`,
`oci-archive:`, `docker-archive:`, `dir:` and `containers-storage:`.
Transfers that do not mention `containers-storage:` use a disposable staging
directory under `$XDG_RUNTIME_DIR/zctr` and leave the local image store
unchanged. `--preserve-digests` rejects any transfer that would rewrite a
manifest or index digest.

### Signing and `policy.json`

`zctr` implements Cosign/Skopeo simple-signing registry attachments
(`sha256-<manifest-hex>.sig`) with ECDSA P-256 SHA-256 keys. Public keys use
standard SPKI PEM (`-----BEGIN PUBLIC KEY-----`) and interoperate directly
with `Skopeo 1.13.3` (`sigstoreSigned` `keyPath` or base64 `keyData`). Multi-platform
indexes sign each member manifest as well as the top-level index so both
`Skopeo` and `zctr` verify multi-architecture copies.

When `--policy FILE` is passed to `pull`, `copy` or `sync` (or when
`$XDG_CONFIG_HOME/zctr/policy.json` exists during any registry pull,
including `run`, `create`, `from`, `build`, `compose up`, `pull`, `copy`
and `sync`), `zctr` evaluates `containers-policy.json` rules
(`insecureAcceptAnything`, `reject`, and `sigstoreSigned` with
`signedIdentity` types `matchRepoDigestOrExact`, `matchExact`,
`matchRepository`, `exactReference` and `exactRepository`) before
downloading image layers.

### Current limits

- `zctr image keygen` writes an unencrypted `0600` private key (`PREFIX.key`),
  whereas `skopeo generate-sigstore-key` writes a passphrase-encrypted
  scrypt private key; public keys and registry `.sig` attachments are
  interoperable in both directions.
- Only ECDSA P-256 sigstore attachments on `docker://` registries are
  supported; OpenPGP (`signedBy`), Fulcio/Rekor keyless OIDC, PKCS#11,
  lookaside signature servers and `daemon:` / `ostree:` / `sif:` transports
  are not implemented.
- Local format conversions emit uncompressed layer tars
  (`application/vnd.oci.image.layer.v1.tar`); compressed layers from remote
  registries and Skopeo copies are preserved when `--preserve-digests` is
  used and unpacked normally on pull or load.

Run `mise run test-registry` with docker-registry and htpasswd on PATH.
It pulls public Alpine and uses a temporary authenticated registry on
IPv4 loopback for uploads. `tests/skopeo_parity.py` exercises zero-layer
inspection, paginated tag listing, multi-platform `copy`/`sync`, sigstore
policy enforcement and selective deletion (set `ZCTR_FETCH_SKOPEO=1` when
`skopeo` is not installed globally to compare directly against a disposable
`Skopeo 1.13.3` binary). The offline suite also covers interrupted transfers,
one-use bearer tokens, a disposable helper and archive corruption.
