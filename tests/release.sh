#!/usr/bin/env bash
# Verifies GoReleaser static archives, ELF headers, Homebrew cask and native CLI smoke tests.
set -euo pipefail

dist_dir=$(cd "${1:-dist}" && pwd)
(cd "$dist_dir" && sha256sum --check checksums.txt)

cask="$dist_dir/homebrew/Casks/zctr.rb"
test -s "$cask"
grep -Fq 'cask "zctr"' "$cask"
grep -Fq 'depends_on :linux' "$cask"
grep -Fq 'on_macos do' "$cask"
grep -Fq 'binary "zctr"' "$cask"
grep -Fq 'bash_completion "completions/zctr.bash"' "$cask"
grep -Fq 'zsh_completion "completions/_zctr"' "$cask"
grep -Fq 'fish_completion "completions/zctr.fish"' "$cask"

python3 - "$dist_dir" <<'PY'
import json, pathlib, struct, sys, tarfile

dist = pathlib.Path(sys.argv[1])
meta = json.loads((dist / "metadata.json").read_text())
version = meta["version"]

PT_DYNAMIC = 2
PT_INTERP = 3
EM_X86_64 = 62
EM_AARCH64 = 183

for goarch, expected_machine in (("amd64", EM_X86_64), ("arm64", EM_AARCH64)):
    archive = dist / f"zctr_{version}_linux_{goarch}.tar.gz"
    assert archive.is_file(), f"missing archive {archive}"
    with tarfile.open(archive, "r:gz") as tf:
        members = tf.getmembers()
        names = {m.name for m in members}
        for required in (
            "zctr",
            "LICENSE",
            "README.md",
            "ROADMAP.md",
            "THIRD_PARTY_NOTICES.md",
            "completions/zctr.bash",
            "completions/_zctr",
            "completions/zctr.fish",
            "docs/install.md",
        ):
            assert required in names, f"{archive.name} missing {required}"
        mtimes = set()
        for m in members:
            assert m.uid == 0 and m.gid == 0, f"{archive.name}:{m.name} leaked uid/gid {m.uid}:{m.gid}"
            assert m.uname in ("", "root") and m.gname in ("", "root"), f"{archive.name}:{m.name} leaked owner {m.uname}:{m.gname}"
            if m.isfile():
                expected_mode = 0o755 if m.name == "zctr" else 0o644
                assert (m.mode & 0o777) == expected_mode, f"{archive.name}:{m.name} mode {oct(m.mode)} != {oct(expected_mode)}"
                mtimes.add(m.mtime)
        assert len(mtimes) == 1 and next(iter(mtimes)) > 0, f"{archive.name} has non-uniform mtimes: {mtimes}"
        elf_bytes = tf.extractfile("zctr").read()
        elf = elf_bytes[:4096]

    for leaked in (b"/home/", b".zig-cache", b".cache/zig"):
        assert leaked not in elf_bytes, f"{archive.name}:zctr leaked build path {leaked!r}"

    assert elf[:4] == b"\x7fELF" and elf[4] == 2 and elf[5] == 1, "expected 64-bit little-endian ELF"
    e_type, e_machine, _, _, e_phoff, _, _, _, e_phentsize, e_phnum = struct.unpack_from("<HHIQQQIHHH", elf, 16)
    assert e_machine == expected_machine, (goarch, e_machine, expected_machine)
    assert e_type == 2, f"expected static ET_EXEC (2), got {e_type}"
    for i in range(e_phnum):
        p_type, = struct.unpack_from("<I", elf, e_phoff + i * e_phentsize)
        assert p_type not in (PT_INTERP, PT_DYNAMIC), f"{archive.name} has dynamic segment p_type={p_type}"
print(f"Verified static ELF64 musl archives for {version} (amd64 + arm64)")
PY

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache"
export XDG_DATA_HOME="$work/data" XDG_RUNTIME_DIR="$work/runtime"
export LD_LIBRARY_PATH=""
unset ZCTR_CONFIG COMPOSE_PROJECT_NAME COMPOSE_FILE

version=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$dist_dir/metadata.json")
case "$(uname -m)" in
    x86_64) goarch=amd64 ;;
    aarch64) goarch=arm64 ;;
    *) echo "Unsupported host arch: $(uname -m)" >&2; exit 1 ;;
esac

mkdir -p "$work/pkg"
tar -xzf "$dist_dir/zctr_${version}_linux_${goarch}.tar.gz" -C "$work/pkg"
cd "$work"
z="$work/pkg/zctr"

ver_json=$("$z" version --json)
python3 - "$version" "$ver_json" <<'PY'
import json, platform, sys
v = json.loads(sys.argv[2])
assert v["version"] == sys.argv[1], (v, sys.argv[1])
assert v["arch"] == platform.machine() and v["os"] == "linux" and v["optimize"] == "safe", v
print(v)
PY

printf 'portable package\n' > content
tar -cf layer.tar content
gzip -c layer.tar > layer.tar.gz
"$z" import layer.tar local/package:check
digest=$("$z" images -q)
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]]
"$z" import layer.tar.gz local/package:gzip
"$z" rmi local/package:gzip
if command -v zstd >/dev/null 2>&1; then
    zstd -q -c layer.tar > layer.tar.zst
    "$z" import layer.tar.zst local/package:zstd
    "$z" rmi local/package:zstd
fi
"$z" save -o image.tar local/package:check
"$z" rmi local/package:check
"$z" gc
"$z" load -i image.tar
test "$("$z" images -q)" = "$digest"
printf 'name: package\nservices:\n  probe:\n    image: local/package:check\n' > compose.yaml
test "$("$z" compose config --services)" = probe
mkdir -p "$work/empty-path"
info_json=$(env PATH="$work/empty-path" "$z" system info --json)
python3 - "$info_json" <<'PY'
import json, sys
info = json.loads(sys.argv[1])
assert isinstance(info.get("crun"), str) and info["crun"].startswith("libcrun "), info
print(f"Embedded runtime: {info['crun']}")
PY
echo "Native $goarch static package, image round trip (tar/gzip/zstd), Compose parsing and embedded libcrun passed"
