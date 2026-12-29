#!/bin/sh
set -eu

# Lightweight `docker` CLI compatibility shim delegating to `zctr`.
# Install on PATH as `docker` (or symlink `zctr` directly to `docker`).
if command -v zctr >/dev/null 2>&1; then
  exec zctr docker "$@"
fi
echo "zctr: binary not found on PATH" >&2
exit 125
