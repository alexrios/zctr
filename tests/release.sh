#!/usr/bin/env bash
# Verifies GoReleaser static archives, .deb packages, ELF headers, Homebrew cask and native CLI smoke tests.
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
import io, json, pathlib, re, struct, sys, tarfile

dist = pathlib.Path(sys.argv[1])
meta = json.loads((dist / "metadata.json").read_text())
version = meta["version"]
checksums = {
    line.split()[1]
    for line in (dist / "checksums.txt").read_text().splitlines()
    if line.strip()
}

PT_DYNAMIC = 2
PT_INTERP = 3
EM_X86_64 = 62
EM_AARCH64 = 183


def read_ar(path: pathlib.Path) -> dict[str, bytes]:
    data = path.read_bytes()
    assert data[:8] == b"!<arch>\n", f"{path.name}: invalid ar magic"
    pos = 8
    members: dict[str, bytes] = {}
    while pos < len(data):
        header = data[pos : pos + 60]
        assert len(header) == 60, f"{path.name}: truncated ar header at {pos}"
        assert header[58:60] == b"`\n", f"{path.name}: bad ar header trailer at {pos}"
        name = header[:16].decode("ascii").strip().rstrip("/")
        size = int(header[48:58].decode("ascii").strip())
        pos += 60
        payload = data[pos : pos + size]
        assert len(payload) == size, f"{path.name}: truncated member {name}"
        members[name] = payload
        pos += size + (size % 2)
    return members


def norm(name: str) -> str:
    return re.sub(r"^\./", "", name).rstrip("/")


def parse_control(text: str) -> dict[str, str]:
    fields: dict[str, str] = {}
    key = None
    for line in text.splitlines():
        if not line:
            continue
        if line[0] in (" ", "\t") and key is not None:
            fields[key] += "\n" + line.strip()
        elif ":" in line:
            k, v = line.split(":", 1)
            key = k.strip()
            fields[key] = v.strip()
    return fields


for goarch, expected_machine in (("amd64", EM_X86_64), ("arm64", EM_AARCH64)):
    archive_name = f"zctr_{version}_linux_{goarch}.tar.gz"
    deb_name = f"zctr_{version}_linux_{goarch}.deb"
    assert archive_name in checksums, f"checksums.txt missing {archive_name}"
    assert deb_name in checksums, f"checksums.txt missing {deb_name}"

    archive = dist / archive_name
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

    deb = dist / deb_name
    assert deb.is_file(), f"missing deb {deb}"
    ar_members = read_ar(deb)
    assert ar_members.get("debian-binary") == b"2.0\n", f"{deb.name}: unexpected debian-binary"
    ctrl_key = next((k for k in ar_members if k.startswith("control.tar.")), None)
    data_key = next((k for k in ar_members if k.startswith("data.tar.")), None)
    assert ctrl_key and data_key, f"{deb.name}: missing control/data tar: {sorted(ar_members)}"

    with tarfile.open(fileobj=io.BytesIO(ar_members[ctrl_key]), mode="r:*") as ctf:
        cmembers = {norm(m.name): m for m in ctf.getmembers() if norm(m.name)}
        for script_name in ("postinst", "postrm"):
            assert script_name in cmembers, f"{deb.name}: control missing {script_name}"
            sm = cmembers[script_name]
            assert sm.uid == 0 and sm.gid == 0, f"{deb.name}:{script_name} leaked uid/gid {sm.uid}:{sm.gid}"
            assert (sm.mode & 0o777) == 0o755, f"{deb.name}:{script_name} mode {oct(sm.mode)} != 0o755"
        control = parse_control(ctf.extractfile(cmembers["control"]).read().decode("utf-8"))
        assert control.get("Package") == "zctr", control
        expected_deb_version = version.lstrip("v").replace("-", "~", 1)
        assert control.get("Version") == expected_deb_version, (control.get("Version"), expected_deb_version)
        assert control.get("Architecture") == goarch, control
        assert control.get("Section") == "admin", control
        assert control.get("Priority") == "optional", control
        assert control.get("Homepage") == "https://github.com/alexrios/zctr", control
        assert control.get("Maintainer") == "Alex Rios <alex.rios1337@gmail.com>", control
        recs = {item.strip() for item in control.get("Recommends", "").split(",") if item.strip()}
        assert {"passt", "uidmap", "ca-certificates"}.issubset(recs), recs
        sugs = {item.strip() for item in control.get("Suggests", "").split(",") if item.strip()}
        assert "gnupg" in sugs, sugs
        assert "conffiles" in cmembers, f"{deb.name}: control missing conffiles"
        conffiles = ctf.extractfile(cmembers["conffiles"]).read().decode("utf-8").splitlines()
        assert "/etc/apparmor.d/zctr" in conffiles, conffiles

    with tarfile.open(fileobj=io.BytesIO(ar_members[data_key]), mode="r:*") as dtf:
        dmembers = {norm(m.name): m for m in dtf.getmembers() if norm(m.name)}
        expected_files = {
            "usr/bin/zctr": 0o755,
            "etc/apparmor.d/zctr": 0o644,
            "usr/share/bash-completion/completions/zctr": 0o644,
            "usr/share/zsh/vendor-completions/_zctr": 0o644,
            "usr/share/fish/vendor_completions.d/zctr.fish": 0o644,
            "usr/share/doc/zctr/LICENSE": 0o644,
            "usr/share/doc/zctr/README.md": 0o644,
            "usr/share/doc/zctr/ROADMAP.md": 0o644,
            "usr/share/doc/zctr/THIRD_PARTY_NOTICES.md": 0o644,
            "usr/share/doc/zctr/docs/install.md": 0o644,
        }
        deb_mtimes = set()
        for rel, mode in expected_files.items():
            assert rel in dmembers, f"{deb.name}: data missing {rel}"
            dm = dmembers[rel]
            assert dm.uid == 0 and dm.gid == 0, f"{deb.name}:{rel} leaked uid/gid {dm.uid}:{dm.gid}"
            assert dm.uname in ("", "root") and dm.gname in ("", "root"), f"{deb.name}:{rel} leaked owner {dm.uname}:{dm.gname}"
            assert (dm.mode & 0o777) == mode, f"{deb.name}:{rel} mode {oct(dm.mode)} != {oct(mode)}"
            deb_mtimes.add(dm.mtime)
        assert len(deb_mtimes) == 1 and next(iter(deb_mtimes)) > 0, f"{deb.name} has non-uniform mtimes: {deb_mtimes}"
        deb_elf = dtf.extractfile(dmembers["usr/bin/zctr"]).read()
        assert deb_elf == elf_bytes, f"{deb.name}: /usr/bin/zctr differs from {archive.name}"
        profile = dtf.extractfile(dmembers["etc/apparmor.d/zctr"]).read().decode("utf-8")
        for needle in (
            "abi <abi/4.0>,",
            "profile zctr /usr/bin/zctr flags=(unconfined)",
            "userns,",
            "include if exists <local/zctr>",
        ):
            assert needle in profile, f"{deb.name}: AppArmor profile missing {needle!r}"

print(f"Verified static ELF64 musl archives and .deb packages for {version} (amd64 + arm64)")
PY

version=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$dist_dir/metadata.json")
if command -v dpkg-deb >/dev/null 2>&1; then
    for goarch in amd64 arm64; do
        dpkg-deb --info "$dist_dir/zctr_${version}_linux_${goarch}.deb"
    done
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache"
export XDG_DATA_HOME="$work/data" XDG_RUNTIME_DIR="$work/runtime"
export LD_LIBRARY_PATH=""
unset ZCTR_CONFIG COMPOSE_PROJECT_NAME COMPOSE_FILE

case "$(uname -m)" in
    x86_64) goarch=amd64 ;;
    aarch64) goarch=arm64 ;;
    *) echo "Unsupported host arch: $(uname -m)" >&2; exit 1 ;;
esac

aa_parser=""
if [ -x /usr/sbin/apparmor_parser ]; then
    aa_parser=/usr/sbin/apparmor_parser
elif command -v apparmor_parser >/dev/null 2>&1; then
    aa_parser=$(command -v apparmor_parser)
fi
if [ -n "$aa_parser" ] && [ -f /etc/apparmor.d/abi/4.0 ]; then
    python3 - "$dist_dir/zctr_${version}_linux_${goarch}.deb" "$work/etc/apparmor.d/zctr" <<'PY'
import io, pathlib, sys, tarfile
data = pathlib.Path(sys.argv[1]).read_bytes()
pos = 8
data_blob = None
while pos < len(data):
    header = data[pos : pos + 60]
    name = header[:16].decode("ascii").strip().rstrip("/")
    size = int(header[48:58].decode("ascii").strip())
    pos += 60
    if name.startswith("data.tar."):
        data_blob = data[pos : pos + size]
        break
    pos += size + (size % 2)
assert data_blob is not None
with tarfile.open(fileobj=io.BytesIO(data_blob), mode="r:*") as tf:
    member = next(m for m in tf.getmembers() if m.name.lstrip("./") == "etc/apparmor.d/zctr")
    out = pathlib.Path(sys.argv[2])
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(tf.extractfile(member).read())
PY
    "$aa_parser" -QT "$work/etc/apparmor.d/zctr" >/dev/null
    echo "Verified AppArmor profile syntax with $aa_parser -QT"
else
    echo "Skipped AppArmor profile syntax check (apparmor_parser or /etc/apparmor.d/abi/4.0 unavailable)"
fi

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
echo "Native $goarch static package, .deb, image round trip (tar/gzip/zstd), Compose parsing and embedded libcrun passed"
