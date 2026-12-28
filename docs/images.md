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
An OCI directory must be new. The Docker format uses manifest.json, a
configuration JSON and uncompressed layer tars. Use one image per archive.
Save and load preserve image settings. Import treats a tar as a flat
filesystem and supplies a default shell command. All paths, file types,
descriptors and uncompressed layers are checked before assigning a tag.
Use `-` for stdin or stdout. Tar output to a terminal is refused.

Run `mise run test-registry` with docker-registry and htpasswd on PATH.
It pulls public Alpine and uses a temporary authenticated registry on
IPv4 loopback for uploads. The offline suite includes an interrupted
transfer, one-use bearer tokens, a disposable helper and archive corruption.
