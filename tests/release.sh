#!/usr/bin/env bash
# Runs on the host architecture without starting containers or contacting a registry.
set -euo pipefail
cd "${1:-zig-out/release}"
sha256sum --check SHA256SUMS
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache"
export XDG_DATA_HOME="$work/data" XDG_RUNTIME_DIR="$work/runtime"
unset ZCTR_CONFIG COMPOSE_PROJECT_NAME COMPOSE_FILE
arch=$(uname -m)
name=zctr-linux-$arch
tar -xzf "$name.tar.gz" -C "$work"
cd "$work"
test -s "$name/LICENSE"
test -s "$name/README.md"
z="$work/$name/bin/zctr"
"$z" version --json | python3 -c '
import json, platform, sys
v = json.load(sys.stdin)
assert v["arch"] == platform.machine() and v["os"] == "linux" and v["optimize"] == "safe", v
print(v)
'
printf 'portable package\n' > content
tar -cf layer.tar content
"$z" import layer.tar local/package:check
digest=$("$z" images -q)
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
"$z" save -o image.tar local/package:check
"$z" rmi local/package:check
"$z" gc
"$z" load -i image.tar
test "$("$z" images -q)" = "$digest"
printf 'name: package\nservices:\n  probe:\n    image: local/package:check\n' > compose.yaml
test "$("$z" compose config --services)" = probe
echo "Native $arch package, image round trip and Compose parsing passed"
