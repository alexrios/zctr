# Architecture

The Zig CLI owns image resolution, metadata and lifecycle decisions. It invokes
crun as an OCI runtime. There is no engine daemon. The client rejects UID 0.
The [usage guide](docs/usage.md) describes the current storage layout.

## Images

`registry.zig` resolves registry names and authentication challenges.
`image.zig` selects a Linux manifest, validates descriptors and atomically
publishes content. `layer.zig` decodes layer archives. `unpacked.zig` verifies
DiffIDs and publishes shared trees by rename. `catalog.zig` collects only
unreachable objects after validating the graph. A shared cache lock covers
resolution and lease creation. Collection takes the exclusive lock.

## Execution

`containers.zig` serializes name reservation and checks crun identity before
signalling a pinned process. `overlay.zig` assembles read-only lower mounts
inside a private mount namespace. `logs.zig` keeps fixed slots and a byte cursor.
A slow reader pins the original files across name reuse. It never holds the
writer lock while waiting on terminal output.

## Trust model

Trust the local account, the installed runtime and the selected images. Content
digests check integrity. Publisher identity, backing filesystem integrity and
protection from the account owner are outside this trust model. No code path
should require a privileged daemon or change system settings.
