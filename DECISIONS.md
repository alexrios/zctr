# Design decisions

- Use Zig 0.17.1, Linux namespaces and crun. Keep the existing verified image
  cache, digest-based references, layer lock protocol and raw log format.
- Keep long-lived definitions and writable state separate from disposable
  runtime files. Serialize name changes and pin identities before waiting.
  Never hold the catalog lock while a client reads output.
- Default published ports to loopback. Require an explicit address for wider
  exposure. Disable automatic port forwarding.
- Use the host's existing unprivileged session facilities for optional
  delegation. Fail explicitly when requested mappings or limits cannot be
  applied. Never install a helper or change host mappings.
- Keep the README short and experimental. Publish source under AGPL-3.0-only.
  Track tests and platform-specific gaps in IMPLEMENTATION_STATUS.md.
