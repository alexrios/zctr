#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C SOURCE_DATE_EPOCH=0
umask 022

out=zig-out/release
mkdir -p "$out"
stage=$(mktemp -d "$out/.build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

for arch in x86_64 aarch64; do
    name=zctr-linux-$arch
    zig build -Dtarget="$arch-linux-gnu.2.36" -Dcpu=baseline \
        -Doptimize=ReleaseSafe -Dstrip=true --prefix "$stage/$name"
    cp -R LICENSE README.md ROADMAP.md docs "$stage/$name/"
    tar -C "$stage" --format=gnu --sort=name --mtime=@0 --owner=0 --group=0 \
        --numeric-owner --mode='u+rwX,go+rX,go-w' -cf - "$name" |
        gzip -n -9 > "$stage/$name.tar.gz"
done

(cd "$stage" && sha256sum zctr-linux-*.tar.gz > SHA256SUMS)
mv "$stage"/zctr-linux-*.tar.gz "$stage/SHA256SUMS" "$out/"
(cd "$out" && sha256sum --check SHA256SUMS)
