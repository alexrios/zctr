"""Exercise the image path offline with a tiny local OCI image."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import gzip
import hashlib
import io
import json
import os
import platform
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def blob(data, media_type):
    sha = digest(data)
    (blobs / sha[7:]).write_bytes(data)
    return dict(digest=sha, size=len(data), mediaType=media_type)


def layer(files, compressed=False):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            if isinstance(data, str):
                info.type = tarfile.SYMTYPE
                info.linkname = data
                data = b""
            info.size = len(data)
            info.mode = 0o755
            archive.addfile(info, io.BytesIO(data))
    tar = buf.getvalue()
    mime = "application/vnd.oci.image.layer.v1.tar"
    desc = blob(gzip.compress(tar), mime + "+gzip") if compressed else blob(tar, mime)
    return desc, digest(tar)


def image(*layers, user="", arch=None, stop_signal=None):
    config = dict(Entrypoint=["/bin/busybox", "sh", "-c"], Cmd=['echo "$VAR:$PWD"'],
                  Env=["PATH=/bin", "VAR=from-image"], WorkingDir="/work", User=user)
    if stop_signal is not None:
        config["StopSignal"] = stop_signal
    cfg = dict(
        architecture=arch or native, os="linux",
        rootfs=dict(type="layers", diff_ids=[diff for _, diff in layers]),
        config=config,
    )
    manifest = dict(
        schemaVersion=2, mediaType="application/vnd.oci.image.manifest.v1+json",
        config=blob(json.dumps(cfg).encode(), "application/vnd.oci.image.config.v1+json"),
        layers=[desc for desc, _ in layers],
    )
    return blob(json.dumps(manifest).encode(), manifest["mediaType"])


def command(desc, *args):
    return [sys.argv[1], "run", "--network=none", "--userns=single", "--pull=never", "fixture@" + desc["digest"], *args]


def run(desc, *args, code=0, error=None):
    p = subprocess.run(command(desc, *args),
                       text=True, capture_output=True, timeout=20)
    assert p.returncode == (125 if error else code), (p.returncode, p.stderr)
    if error:
        assert p.stderr.strip() == "zctr: " + error, p.stderr
    return p.stdout.strip()


def tree_state(directory):
    def state(path):
        st = path.lstat()
        return st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns

    return {p.relative_to(directory): state(p) for p in [directory, *directory.rglob("*")]}


def test_shared_layers(ref, base, upper):
    base_key, upper_key = base[1][7:], upper[1][7:]
    # A cancelled writer can leave a staging directory. Only a complete
    # publication may be shared by simultaneous first runs.
    stale = layers / f".{base_key}.partial"
    stale.mkdir(parents=True)
    (stale / "incomplete").touch()
    with ThreadPoolExecutor(max_workers=4) as pool:
        assert list(pool.map(run, [ref] * 4)) == ["from-image:/work"] * 4
    assert not stale.exists()
    assert {p.name for p in layers.iterdir() if p.is_dir()} == {base_key, upper_key}
    snapshot = tree_state(layers / base_key / "rootfs")
    top = tree_state(layers / upper_key / "rootfs")
    assert run(ref, "/bin/busybox cat /alias") == "upper"

    other = layer({"work/other": b"another image"})
    assert run(image(base, other), 'test -e old && test ! -e new && /bin/busybox cat other') == "another image"
    assert run(image(base), "/bin/busybox cat /replace") == "lower"
    assert tree_state(layers / base_key / "rootfs") == snapshot

    # Different encodings can share the same changeset. An unrelated tar
    # claiming an already cached DiffID must still be rejected.
    tar = (blobs / upper[0]["digest"][7:]).read_bytes()
    compressed = blob(gzip.compress(tar), upper[0]["mediaType"] + "+gzip")
    assert run(image(base, (compressed, upper[1])), "/bin/busybox cat new") == "upper"
    assert tree_state(layers / upper_key / "rootfs") == top
    run(image(base, (other[0], upper[1])), error="DigestMismatch")
    assert run(image(base, upper, base), 'test -f old && /bin/busybox cat /replace') == "lower"

    # Exercise a nested whiteout, a deleted and recreated directory, and
    # a root opaque marker, including deletions listed after additions.
    nested = layer({"work/.wh.old": b"", "work/fresh": b"new"})
    run(image(base, nested), "test ! -e old && test -f fresh && test ! -e .wh.old")
    recreated = layer({"work/fresh": b"new", ".wh.work": b""})
    run(image(base, recreated), "test ! -e old && test -f fresh")
    reset = layer({".wh..wh..opq": b""})
    run(image(other, reset, base), "test -e old && test ! -e other")
    assert not list(layers.glob(".*.partial"))

    directory = layers / nested[1][7:]
    metadata = directory / "info.json"
    record = json.loads(metadata.read_bytes())
    assert record["whiteouts"]["files"]
    record["whiteouts"]["files"] = False
    metadata.write_text(json.dumps(record))
    run(image(base, nested), error="InvalidLayerCache")
    shutil.rmtree(directory)
    run(image(base, nested), "test ! -e old && test -f fresh")
    assert tree_state(layers / base_key / "rootfs") == snapshot


def test_link_attributes(base):
    def linked(target):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as archive:
            data = b"shared-hardlink"
            item = tarfile.TarInfo("var/source")
            item.mode, item.size = 0o4755, len(data)
            item.pax_headers = {"SCHILY.xattr.user.comment": "fixture",
                                "SCHILY.xattr.user.overlay.opaque": "y"}
            archive.addfile(item, io.BytesIO(data))
            sym = tarfile.TarInfo("var/álias")
            sym.type, sym.linkname = tarfile.SYMTYPE, "文字"
            archive.addfile(sym)
            alias = tarfile.TarInfo("var/alias")
            alias.type, alias.linkname = tarfile.LNKTYPE, target
            archive.addfile(alias)
        data = buf.getvalue()
        return blob(data, "application/vnd.oci.image.layer.v1.tar"), digest(data)

    link = linked("var/source")
    assert run(image(base, link), "/bin/busybox cat /var/alias") == "shared-hardlink"
    path = layers / link[1][7:] / "rootfs/var"
    assert os.readlink(path / "álias") == "文字"
    assert (path / "source").samefile(path / "alias")
    assert (path / "source").stat().st_mode & 0o7777 == 0o755
    assert os.getxattr(path / "source", "user.comment") == b"fixture"
    assert "user.overlay.opaque" not in os.listxattr(path / "source")
    for target in ("/outside", "../outside", "var/../../outside", "var/álias"):
        run(image(base, linked(target)), error="UnsafeLayerPath")

    def crafted(member):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as archive:
            archive.addfile(member, io.BytesIO(b"x") if member.isfile() and member.size else None)
        raw = buf.getvalue()
        return blob(raw, "application/vnd.oci.image.layer.v1.tar"), digest(raw)

    trailing = tarfile.TarInfo("var/badfile/")
    trailing.type, trailing.size, trailing.mode = tarfile.REGTYPE, 1, 0o644
    run(image(base, crafted(trailing)), error="InvalidArchive")

    trailing_sym = tarfile.TarInfo("var/badsym/")
    trailing_sym.type, trailing_sym.linkname = tarfile.SYMTYPE, "target"
    run(image(base, crafted(trailing_sym)), error="UnsafeLayerPath")

    empty_sym = tarfile.TarInfo("var/emptylink")
    empty_sym.type, empty_sym.linkname = tarfile.SYMTYPE, ""
    run(image(base, crafted(empty_sym)), error="UnsafeLayerPath")

    escape = tarfile.TarInfo("var/../../escape")
    escape.type, escape.size, escape.mode = tarfile.REGTYPE, 1, 0o644
    run(image(base, crafted(escape)), error="UnsafeLayerPath")

    # A higher layer replacing a directory with a symlink must not break
    # subordinate ownership application on obscured lower entries.
    lower_buf = io.BytesIO()
    with tarfile.open(fileobj=lower_buf, mode="w", format=tarfile.PAX_FORMAT) as archive:
        d = tarfile.TarInfo("legacy")
        d.type, d.mode = tarfile.DIRTYPE, 0o755
        archive.addfile(d)
        owned = tarfile.TarInfo("legacy/item")
        owned.size, owned.mode, owned.uid, owned.gid = 2, 0o644, 42, 42
        archive.addfile(owned, io.BytesIO(b"ok"))
    lower_raw = lower_buf.getvalue()
    lower_owned = blob(lower_raw, "application/vnd.oci.image.layer.v1.tar"), digest(lower_raw)
    replaced = layer({".wh.legacy": b"", "real": b"target", "legacy": "real"})
    assert run(image(base, lower_owned, replaced), "/bin/busybox cat /legacy") == "target"
    assert not list(layers.glob(".*.partial"))


def test_layer_limit(base):
    # Even at the layer limit, the mount options must fit in a kernel page.
    chain = [base] + [layer({f"work/file-{i}": b"x", "work/top": str(i).encode()}) for i in range(1, 128)]
    ref = image(*chain)
    for _ in range(2):
        assert run(ref, "test -f old && test -f file-1 && /bin/busybox cat top") == "127"
    run(image(*chain, base), error="TooManyLayers")


def test_overlay(ref):
    before = {p.name: digest(p.read_bytes()) for p in blobs.iterdir()}
    for kind, host_id in (("uid", os.getuid()), ("gid", os.getgid())):
        mapping = run(ref, f"/bin/busybox cat /proc/self/{kind}_map")
        assert mapping.split() == ["0", str(host_id), "1"]
    # Hold one container open while another reads the same image.
    script = """
        set -e
        /bin/busybox awk '$2 == "/" && $3 == "overlay" && $4 ~ /^rw,/ { ok=1 } END { exit !ok }' /proc/mounts
        /bin/busybox grep -q '^CapEff:[[:space:]]*0000000000000000$' /proc/self/status
        /bin/busybox grep -q '^NoNewPrivs:[[:space:]]*1$' /proc/self/status
        echo private >/alias
        /bin/busybox chmod 600 /replace
        /bin/busybox rm /work/new
        echo mine >/created
        /bin/busybox mkdir /hidden
        echo hidden >/hidden/file
        /bin/busybox chmod 000 /hidden
        echo ready
        read -r reply
        test "$reply" = done
        test "$(/bin/busybox cat /replace)" = private
        test "$(/bin/busybox stat -c %a /replace)" = 600
        test ! -e /work/new
        test "$(/bin/busybox cat /created)" = mine
        exit 42
    """
    pristine = """
        set -e
        test "$(/bin/busybox cat /alias)" = upper
        test "$(/bin/busybox stat -c %a /replace)" = 755
        test "$(/bin/busybox cat /work/new)" = upper
        test ! -e /created
        test ! -e /hidden
    """
    with subprocess.Popen(command(ref, script), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as first:
        assert select.select([first.stdout], [], [], 20)[0], "first container timed out"
        assert first.stdout.readline() == "ready\n"
        run(ref, pristine + "echo other >/created")
        first.communicate("done\n", timeout=20)
        assert first.returncode == 42
    run(ref, pristine)
    assert {p.name: digest(p.read_bytes()) for p in blobs.iterdir()} == before


native = {"x86_64": "amd64", "aarch64": "arm64", "riscv64": "riscv64"}[platform.machine()]
with tempfile.TemporaryDirectory() as cache:
    cache_home = Path(cache) / "cache with spaces,colon:ok"
    os.environ["XDG_RUNTIME_DIR"] = str(Path(cache) / "runtime")
    os.environ["XDG_DATA_HOME"] = str(Path(os.environ["XDG_RUNTIME_DIR"]).parent / "data")
    os.environ["XDG_CONFIG_HOME"] = str(Path(os.environ["XDG_RUNTIME_DIR"]).parent / "config")
    os.environ["XDG_CACHE_HOME"] = str(cache_home)
    blobs = cache_home / "zctr/blobs/sha256"
    layers = cache_home / "zctr/layers/v1"
    blobs.mkdir(parents=True)
    base = layer({"bin/busybox": Path(shutil.which("busybox")).read_bytes(),
                  "work/old": b"lower", "remove": b"", "replace": b"lower"}, True)
    upper = layer({"work/new": b"upper", "work/.wh..wh..opq": b"", ".wh.remove": b"",
                   "replace": b"upper", ".wh.replace": b"", "alias": "/replace"})
    manifest = image(base, upper)
    index = dict(schemaVersion=2, mediaType="application/vnd.oci.image.index.v1+json", manifests=[
        dict(image(base, arch="other"), platform=dict(os="linux", architecture="other")),
        dict(manifest, platform=dict(os="linux", architecture=native)),
    ])
    ref = blob(json.dumps(index).encode(), index["mediaType"])
    test_shared_layers(ref, base, upper)
    assert run(ref) == "from-image:/work"
    assert run(ref, 'test ! -e old && test ! -e /remove && test ! -e .wh..wh..opq && '
                    'test -f new && /bin/busybox cat /alias') == "upper"
    test_overlay(ref)
    test_link_attributes(base)
    test_layer_limit(base)
    if shutil.which("zstd"):
        raw = (blobs / upper[0]["digest"][7:]).read_bytes()
        compressed = subprocess.check_output(["zstd", "-q", "-c"], input=raw)
        zlayer = blob(compressed, upper[0]["mediaType"] + "+zstd"), upper[1]
        assert run(image(base, zlayer), "/bin/busybox cat new") == "upper"

    # Docker schema 2 uses its own media types for the same objects.
    docker = json.loads((blobs / manifest["digest"][7:]).read_bytes())
    docker["mediaType"] = "application/vnd.docker.distribution.manifest.v2+json"
    docker["config"]["mediaType"] = "application/vnd.docker.container.image.v1+json"
    docker["layers"][0]["mediaType"] = "application/vnd.docker.image.rootfs.diff.tar.gzip"
    docker["layers"][1]["mediaType"] = "application/vnd.docker.image.rootfs.diff.tar"
    assert run(blob(json.dumps(docker).encode(), docker["mediaType"])) == "from-image:/work"

    run(image(base, arch="other"), error="NoMatchingPlatform")
    run(image(base, user="1001"), error="UnmappedImageUser")
    run(image((base[0], digest(b"wrong"))), error="DigestMismatch")
    run(image((dict(base[0], size=1), base[1])), error="SizeMismatch")
    run(image(layer({"../outside": b""})), error="UnsafeLayerPath")
    run(image(layer({"/absolute": b""})), error="UnsafeLayerPath")
    run(image(layer({"a": cache, "a/child": b""})), error="NotDir")
    run(image(layer({".wh...": b""})), error="InvalidWhiteout")

    assert not list(layers.glob(".*.partial"))
    isolated = layer({"work/new": b"hello"})
    isolated_ref = image(base, isolated)
    assert run(isolated_ref, "/bin/busybox cat new") == "hello"
    (layers / isolated[1][7:] / "rootfs/work/new").write_bytes(b"other")
    run(isolated_ref, error="InvalidLayerCache")

    stamp = blobs.parent.parent / "verified" / base[0]["digest"][7:]
    assert stamp.is_file() and stamp.stat().st_size == 64

    cached = blobs / base[0]["digest"][7:]
    data = cached.read_bytes()
    assert len(data) > 256
    mid = len(data) // 2
    cached.write_bytes(data[:mid] + bytes([data[mid] ^ 1]) + data[mid + 1:])
    run(ref, error="DigestMismatch")
    cached.write_bytes(bytes([data[0] ^ 1]) + data[1:])
    run(ref, error="DigestMismatch")
    cached.unlink()
    run(ref, error="ImageNotCached")
print("Offline OCI image tests passed")


def zctr(*args, error=None):
    p = subprocess.run([sys.argv[1], *args], text=True, capture_output=True, timeout=20)
    assert p.returncode == (125 if error else 0), (args, p.stderr)
    if error:
        assert p.stderr.strip() == "zctr: " + error, p.stderr
    return p.stdout.strip()


def test_catalog(root):
    assert len(zctr("images").splitlines()) == 1
    assert "0 bytes" in zctr("gc", "--dry-run")
    zctr("rmi", "alpha", error="ImageNotCached")
    assert not root.exists()
    blobs.mkdir(parents=True)
    refs = root / "refs"
    refs.mkdir()
    base = layer({"bin/busybox": Path(shutil.which("busybox")).read_bytes(), "work/shared": b"base"}, True)
    first = layer({"work/first": b"one"})
    manifest = image(base, first)
    idx = dict(schemaVersion=2, mediaType="application/vnd.oci.image.index.v1+json",
               manifests=[dict(manifest, platform=dict(os="linux", architecture=native))])
    alpha = blob(json.dumps(idx).encode(), idx["mediaType"])

    # Older caches contain only the hash of a tag and its manifest digest.
    prefix = "registry-1.docker.io/library/"
    key = digest((prefix + "alpha:latest").encode())[7:]
    (refs / key).write_text(alpha["digest"])
    assert "ref@" + key in zctr("images")
    assert "0 bytes" in zctr("gc")
    refs.rename(root / "missing")
    zctr("gc", error="MissingReferences")
    (root / "missing").rename(refs)
    for short in (key[:-1], key[:16]):
        (refs / key).rename(refs / short)
        zctr("gc", error="InvalidReference")
        (refs / short).rename(refs / key)
    zctr("run", "--pull=never", "alpha")
    alias = digest(b"registry-1.docker.io/library/alias:latest")[7:]
    (refs / alias).write_text(alpha["digest"])
    zctr("rmi", alpha["digest"], error="AmbiguousImageDigest")
    zctr("rmi", "ref@" + alias)
    assert (refs / key).exists()

    second = layer({"work/second": b"two"})
    beta = image(base, second)
    assert run(beta) == "from-image:/work"
    rows = [row.split("\t") for row in zctr("images").splitlines()[1:]]
    assert rows[0] == [prefix + "alpha:latest", alpha["digest"], "2", str(base[0]["size"] + first[0]["size"])]
    assert rows[1][:2] == [prefix + "fixture@" + beta["digest"], beta["digest"]]
    shared = layers / base[1][7:] / "rootfs"
    original = tree_state(shared)

    # A damaged retained graph must stop collection before any unlink.
    garbage = blob(b"abandoned", "unused")
    orphan = blobs / garbage["digest"][7:]
    unfinished = blobs / "096b07c32abc0def"
    unfinished.write_bytes(b"interrupted download")
    partial = layers / (".%s.partial" % first[1][7:])
    partial.mkdir()
    (partial / "unfinished").touch()
    outside = root.parent / "outside"
    outside.mkdir()
    (outside / "keep").write_bytes(b"untouched")
    (partial / "link").symlink_to(outside)
    selected = blobs / manifest["digest"][7:]
    data = selected.read_bytes()
    selected.write_bytes(b"?" + data[1:])
    before = tree_state(root)
    zctr("gc", error="DigestMismatch")
    assert tree_state(root) == before
    selected.write_bytes(data)

    # Removing the last tag while crun is running must retain its full graph.
    cmd = [sys.argv[1], "run", "--pull=never", "alpha",
           "echo ready; read -r reply; /bin/busybox cat first shared"]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as running:
        assert select.select([running.stdout], [], [], 20)[0]
        assert running.stdout.readline() == "ready\n"
        zctr("rmi", "docker.io/library/alpha:latest")
        zctr("run", "--pull=never", "alpha", error="ImageNotCached")
        before = tree_state(root)
        preview = zctr("gc", "--dry-run")
        assert orphan.name in preview and "active=1" in preview
        assert tree_state(root) == before
        result = zctr("gc")
        assert "blobs=1, layers=0, partials=2, active=1" in result
        assert preview.splitlines()[-1].replace("Would reclaim", "Reclaimed") == result
        assert selected.exists() and not orphan.exists() and not partial.exists() and not unfinished.exists()
        assert (outside / "keep").read_bytes() == b"untouched"
        assert running.communicate("done\n", timeout=20)[0] == "onebase"
        assert running.returncode == 0

    assert "blobs=4, layers=1" in zctr("gc")
    assert not selected.exists() and not (layers / first[1][7:]).exists()
    assert run(beta, "/bin/busybox cat second shared") == "twobase"
    assert (blobs / base[0]["digest"][7:]).exists()

    # A different encoding keeps the unpacked DiffID alive independently.
    raw = gzip.decompress((blobs / base[0]["digest"][7:]).read_bytes())
    plain = image((blob(raw, "application/vnd.oci.image.layer.v1.tar"), base[1]))
    run(plain)
    zctr("rmi", beta["digest"])
    zctr("gc")
    assert not (blobs / base[0]["digest"][7:]).exists()
    assert tree_state(shared) == original
    assert run(plain, "/bin/busybox cat shared") == "base"
    zctr("rmi", "fixture@" + plain["digest"])
    assert "layers=1" in zctr("gc")
    assert "0 bytes" in zctr("gc")
    assert len(zctr("images").splitlines()) == 1
    assert not any(p.is_file() for p in root.rglob("*"))


def test_storage(root):
    busybox = Path(shutil.which("busybox")).read_bytes()
    base = layer({"bin/busybox": busybox, "work/initial": b"seed", "unsafe": "/work"})
    name = "fixture@" + image(base)["digest"]
    bind = root.parent / "host directory"
    bind.mkdir()
    (bind / "source").write_bytes(b"host")
    flags = ("--network=none", "--pull=never", "--userns=single")
    zctr("volume", "create", "../bad", error="InvalidVolumeName")
    assert zctr("volume", "create", "persist") == "persist"
    assert json.loads(zctr("volume", "inspect", "persist"))["mountpoint"] is None
    assert zctr("run", "--rm", *flags, "-v", "persist:/work", "-v", f"{bind}:/bind:ro",
                "--read-only", "--tmpfs", "/scratch:size=2m,mode=1777", name,
                "set -e; /bin/busybox cat initial /bind/source; echo data >row; "
                "! /bin/busybox touch /bind/extra; echo scratch >/scratch/file; "
                "! /bin/busybox touch /new") == "seedhost"
    assert not (bind / "extra").exists()
    assert zctr("run", "--rm", *flags, "-v", f"{bind}:/tmp/data:ro", name, "/bin/busybox cat /tmp/data/source") == "host"
    zctr("run", "--rm", *flags, "--tmpfs", "/dev/shm", name, "true", error="ReservedMountPath")
    zctr("run", "--rm", *flags, "--tmpfs", "/foo", "--tmpfs", "/foo", name, "true", error="OverlappingMounts")
    assert zctr("run", "--rm", *flags, "--tmpfs", "/foo", "--tmpfs", "/foo/bar", name,
                "echo nested >/foo/bar/f && /bin/busybox cat /foo/bar/f") == "nested"
    assert zctr("run", "--rm", *flags, "-v", "/var", "-v", f"{bind}:/var/data:ro", name,
                "/bin/busybox cat /var/data/source") == "host"
    assert zctr("run", "--rm", *flags, "-v", f"{bind}:/var/data:ro", "-v", "/var", name,
                "/bin/busybox cat /var/data/source") == "host"
    assert zctr("run", "--rm", *flags, "--tmpfs", "/var", "-v", f"{bind}:/var/data:ro", name,
                "/bin/busybox cat /var/data/source") == "host"
    assert zctr("run", "--rm", *flags, "-v", "persist:/var", "-v", f"{bind}:/var/data:ro", name,
                "/bin/busybox cat /var/data/source") == "host"
    assert zctr("run", "--rm", *flags, "--mount", "type=volume,source=persist,target=/work,readonly",
                "--mount", f"type=bind,src={bind}/source,dst=/file", name,
                "/bin/busybox cat row /file; echo changed >/file; ! echo x >row") == "data\nhost"
    assert (bind / "source").read_text() == "changed\n"
    assert zctr("run", "--rm", *flags, "-v", "/work", name, "/bin/busybox cat initial") == "seed"
    assert zctr("volume", "ls", "-q") == "persist"
    cid = zctr("create", *flags, "-v", "persist:/work", name, "/bin/busybox cat row")
    assert json.loads(zctr("volume", "inspect", "persist"))["references"] == 1
    zctr("volume", "rm", "persist", error="VolumeInUse")
    zctr("start", cid)
    assert zctr("wait", cid) == "0"
    zctr("volume", "create", "unreferenced")
    assert zctr("volume", "prune") == "unreferenced"
    zctr("volume", "rm", "persist", error="VolumeInUse")
    assert zctr("logs", cid) == "data"
    zctr("rm", cid)
    zctr("volume", "rm", "persist")
    assert not zctr("volume", "ls", "-q")
    assert (bind / "source").read_text() == "changed\n"
    zctr("run", "--rm", *flags, "-v", f"{bind}:/../escape", name, "true", error="InvalidContainerPath")
    bad = subprocess.run([sys.argv[1], "run", "--rm", *flags, "-v", f"{bind}:/unsafe", name, "true"],
                         capture_output=True, timeout=10)
    assert bad.returncode == 125 and b"UnsafeMountDestination" in bad.stderr, bad
    zctr("rmi", name)
    zctr("gc")

    # Symlinked ancestor paths (e.g. usr-merge /lib -> usr/lib) must resolve
    # safely inside the container root while keeping leaf and escape checks.
    sym_base = layer({
        "bin/busybox": busybox,
        "lib": "usr/lib",
        "abslib": "/usr/lib",
        "var/run": "../run",
        "badproc": "/proc",
        "badetc": "/etc",
        "loop": "loop",
        "unsafe": "/work",
        "usr/lib/existing/seed": b"ok",
    })
    sym_name = "fixture@" + image(sym_base)["digest"]
    assert zctr("volume", "create", "symvol") == "symvol"
    assert zctr("run", "--rm", *flags, "-v", f"{bind}:/lib/modules:ro", sym_name,
                "/bin/busybox cat /lib/modules/source /usr/lib/modules/source") == "changed\nchanged"
    assert zctr("run", "--rm", *flags, "-v", f"{bind}:/abslib/modules:ro", sym_name,
                "/bin/busybox cat /abslib/modules/source") == "changed"
    assert zctr("run", "--rm", *flags, "-v", f"{bind}/source:/lib/modules/file:ro", sym_name,
                "/bin/busybox cat /lib/modules/file") == "changed"
    assert zctr("run", "--rm", *flags, "-v", f"{bind}:/var/run/app:ro", sym_name,
                "/bin/busybox cat /var/run/app/source /run/app/source") == "changed\nchanged"
    assert zctr("run", "--rm", *flags, "--tmpfs", "/lib/scratch:size=2m", sym_name,
                "echo ok >/lib/scratch/f && /bin/busybox cat /usr/lib/scratch/f") == "ok"
    assert zctr("run", "--rm", *flags, "-v", "symvol:/lib/existing", sym_name,
                "/bin/busybox cat /usr/lib/existing/seed") == "ok"
    for bad_args, err in (
        (("-v", f"{bind}:/unsafe"), "UnsafeMountDestination"),
        (("-v", f"{bind}:/badproc/sub"), "ReservedMountPath"),
        (("-v", f"{bind}:/badetc/resolv.conf"), "ReservedMountPath"),
        (("-v", f"{bind}:/loop/sub"), "SymLinkLoop"),
        (("-v", f"{bind}:/lib/dup", "-v", f"{bind}:/usr/lib/dup"), "OverlappingMounts"),
    ):
        p = subprocess.run([sys.argv[1], "run", "--rm", *flags, *bad_args, sym_name, "true"],
                           text=True, capture_output=True, timeout=10)
        assert p.returncode == 125 and ("zctr: " + err) in p.stderr.splitlines(), (bad_args, p.stderr)
    zctr("volume", "rm", "symvol")
    zctr("rmi", sym_name)
    zctr("gc")


def test_stop_signal(root):
    busybox = Path(shutil.which("busybox")).read_bytes()
    base = layer({"bin/busybox": busybox, "work/ok": b"1"}, True)
    name = "fixture@" + image(base, stop_signal="SIGRTMIN+3")["digest"]
    flags = ("--network=none", "--pull=never", "--userns=single")
    zctr("run", "--rm", *flags, "--stop-signal", "SIGRTMIN+31", name, "true", error="InvalidSignal")
    # PID 1 in a Linux PID namespace ignores unhandled signals, so install a
    # handler for signal 37 (glibc/systemd SIGRTMIN+3) to prove delivery.
    trap_cmd = "trap 'echo CAUGHT37; exit 37' 37; echo READY; while :; do /bin/busybox sleep 0.02; done"

    def wait_ready(cid):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if "READY" in zctr("logs", cid):
                return
            time.sleep(0.02)
        raise AssertionError("container did not print READY")

    cid = zctr("run", "-d", *flags, name, trap_cmd)
    try:
        info = json.loads(zctr("inspect", cid))
        assert info["stop_signal"] == 37, info
        wait_ready(cid)
        zctr("stop", cid)
        assert zctr("wait", cid) == "37"
        assert "CAUGHT37" in zctr("logs", cid)
    finally:
        zctr("rm", "-f", cid)

    cid2 = zctr("run", "-d", *flags, "--stop-signal", "SIGRTMIN+3", name, trap_cmd)
    try:
        wait_ready(cid2)
        zctr("kill", "-s", "SIGRTMIN+3", cid2)
        assert zctr("wait", cid2) == "37"
        assert "CAUGHT37" in zctr("logs", cid2)
    finally:
        zctr("rm", "-f", cid2)
    zctr("rmi", name)
    zctr("gc")


def test_persistence(root):
    base = layer({"bin/busybox": Path(shutil.which("busybox")).read_bytes(),
                  "work/value": b"original", "work/once": b"one"}, True)
    name = "fixture@" + image(base)["digest"]
    cid = zctr("create", "--name", "persistent", "--network=none", "--pull=never", name,
               "echo run >> value; /bin/busybox rm -f once; /bin/busybox cat value; exit 63")
    shared = layers / base[1][7:] / "rootfs"
    initial = tree_state(shared)
    zctr("rmi", name)
    assert "layers=0" in zctr("gc")
    zctr("start", cid)
    assert zctr("wait", cid) == "63"
    assert zctr("logs", cid) == "originalrun"
    assert "layers=0" in zctr("gc")
    shutil.rmtree(os.environ["XDG_RUNTIME_DIR"])
    assert zctr("start", "persistent") == cid
    assert zctr("wait", cid) == "63"
    assert zctr("logs", cid) == "originalrun\nrun"
    assert tree_state(shared) == initial
    zctr("rm", "persistent")
    assert "layers=1" in zctr("gc")
    assert not shared.exists()


def test_detached(root):
    base = layer({"bin/busybox": Path(shutil.which("busybox")).read_bytes(), "work/id": b"shared"}, True)
    name = "fixture@" + image(base)["digest"]
    runtime = Path(os.environ["XDG_RUNTIME_DIR"])
    bundles = runtime / "zctr/containers"
    leases = root / "leases"
    command = ("run", "-d", "--pull=never", name, "exec /bin/busybox sleep 60")
    try:
        first = zctr(*command)
        last = zctr(*command)
        assert {p.name for p in leases.iterdir()} == {first, last}
        zctr("rmi", name)
        assert "layers=0, partials=0, active=1" in zctr("gc")
        # A busy cache must not stall container control. A later sweep
        # collects the expired lease and preserves the other user's image.
        lock = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            zctr("rm", "-f", first)
            assert (leases / first).exists() and last in zctr("ps")
        finally:
            os.close(lock)
        assert "layers=0, partials=0, active=1" in zctr("gc")
        assert not (leases / first).exists() and (leases / last).exists()

        # Detached crun exits and the supervisor adopts the workload.
        # Pin the supervisor and verify its bundle before simulating a crash.
        bundle = bundles / last
        pid = int((bundle / "pid").read_text())
        deadline = time.monotonic() + 5
        while True:
            parent = Path("/proc") / Path(f"/proc/{pid}/stat").read_text().split()[3]
            if (parent / "comm").read_text().strip() == "zctr-watch":
                break
            assert time.monotonic() < deadline, "workload was not adopted"
            time.sleep(.01)
        supervisor = os.pidfd_open(int(parent.name))
        workload = os.pidfd_open(pid)
        try:
            if ((parent / "comm").read_text().strip() != "zctr-watch" or
                    not (parent / "cwd").samefile(bundle)):
                raise AssertionError("unexpected runtime process")
            signal.pidfd_send_signal(supervisor, signal.SIGKILL)
            assert select.select([supervisor], [], [], 5)[0]
            if not select.select([workload], [], [], .1)[0]:
                assert last in zctr("ps")
                zctr("rm", last, error="ContainerRunning")
                os.environ["XDG_RUNTIME_DIR"] = str(runtime.parent / "other")
                try:
                    assert "layers=0, partials=0, active=1" in zctr("gc")
                finally:
                    os.environ["XDG_RUNTIME_DIR"] = str(runtime)
                assert (layers / base[1][7:] / "rootfs/work/id").read_bytes() == b"shared"
                zctr("stop", "-t", "0", last)
                assert select.select([workload], [], [], 5)[0]
        finally:
            os.close(supervisor)
            os.close(workload)
        zctr("rm", last)
        assert not list(leases.iterdir()) and not list(bundles.iterdir())
        assert "layers=1, partials=0, active=0" in zctr("gc")
    finally:
        for path in bundles.glob("?" * 32):
            subprocess.run([sys.argv[1], "rm", "-f", path.name], timeout=10, capture_output=True)


with tempfile.TemporaryDirectory() as cache:
    os.environ["XDG_CACHE_HOME"] = cache
    os.environ["XDG_RUNTIME_DIR"] = str(Path(cache) / "runtime")
    os.environ["XDG_DATA_HOME"] = str(Path(os.environ["XDG_RUNTIME_DIR"]).parent / "data")
    os.environ["XDG_CONFIG_HOME"] = str(Path(os.environ["XDG_RUNTIME_DIR"]).parent / "config")
    root = Path(cache) / "zctr"
    blobs = root / "blobs/sha256"
    layers = root / "layers/v1"
    test_catalog(root)
    test_storage(root)
    test_stop_signal(root)
    test_persistence(root)
    test_detached(root)
print("Offline image catalog and garbage collection tests passed")
