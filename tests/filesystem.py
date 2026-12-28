"""Exercise private OverlayFS views, live copies and OCI snapshots offline."""
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())


def z(*args, fail=False):
    r = subprocess.run([binary, *args], capture_output=True, timeout=30)
    assert r.returncode == (125 if fail else 0), (args, r.returncode, r.stdout[:100], r.stderr[-500:])
    return r.stderr if fail else r.stdout


def fixture(root):
    fs = root / "image.tar"
    with tarfile.open(fs, "w") as tar:
        for path, data in (("bin/busybox", Path(shutil.which("busybox")).read_bytes()),
                           ("old", b"before"), ("gone", b"whiteout"), ("dir/hidden", b"lower")):
            entry = tarfile.TarInfo(path)
            entry.size, entry.mode = len(data), 0o755
            tar.addfile(entry, io.BytesIO(data))
    z("import", fs, "base:fs")
    return fs


def exercise(root):
    fs = fixture(root)
    busy = "/bin/busybox"
    flags = ("--network=none", "--pull=never", "--userns=single")
    orig = z("save", "base:fs")
    cid = z("create", *flags, "-e", "SYNTHETIC=runtime-only", "base:fs", busy, "sh", "-ec",
            'echo changed >old; /bin/busybox rm gone; /bin/busybox ln new link; '
            '/bin/busybox rm -rf dir; /bin/busybox mkdir dir; echo newer >dir/after').decode().strip()
    src = root / "input"
    src.write_bytes(b"inserted")
    src.chmod(0o751)
    z("cp", "-a", src, cid + ":/new")
    z("cp", cid + ":/new", root / "output")
    assert (root / "output").read_bytes() == src.read_bytes()
    assert (root / "output").stat().st_mode & 0o777 == 0o751
    symlink = root / "link"
    symlink.symlink_to(src)
    assert b"UnsafeLinkTarget" in z("cp", symlink, cid + ":/bad", fail=True)
    z("cp", cid + ":/new", symlink, fail=True)
    assert symlink.is_symlink()
    z("cp", src, cid + ":/../outside", fail=True)
    assert not (root / "outside").exists()
    alias = root / "storage"
    alias.symlink_to(root / "cache/zctr")
    for action in (("cp", cid + ":/new", alias / "bad"), ("export", "-o", alias / "bad", cid),
                   ("save", "-o", alias / "bad", "base:fs")):
        assert b"EngineStorageWriteForbidden" in z(*action, fail=True)
    assert not (alias / "bad").exists()
    z("start", cid)
    assert z("wait", cid) == b"0\n"
    lines = z("diff", cid).splitlines()
    assert {b"C /old", b"A /new", b"D /gone", b"A /dir/after"} <= set(lines), lines
    reports = [json.loads(line) for line in z("diff", "--json", cid).splitlines()]
    assert {"kind": "D", "path": "/gone"} in reports
    view = Path(z("mount", "--timeout=10", cid).decode().strip())
    try:
        assert (view / "new").read_bytes() == b"inserted"
        (view / "mounted").write_bytes(b"temporary view")
        os.setxattr(view / "mounted", "user.test", b"value")
        for cmd in ("start", "rm", "commit", "mount"):
            assert b"FilesystemBusy" in z(cmd, cid, fail=True)
    finally:
        z("unmount", cid)
    assert not view.exists()
    digest = z("commit", cid, "local:snapshot")
    assert z("commit", cid, "local:repeat") == digest
    assert b"runtime-only" not in z("save", "local:snapshot")
    z("export", "-o", root / "flat.tar", cid)
    with tarfile.open(root / "flat.tar") as tar:
        assert tar.extractfile("mounted").read() == b"temporary view"
        assert tar.getmember("mounted").pax_headers["SCHILY.xattr.user.test"] == "value"
        assert "dir/hidden" not in tar.getnames() and "gone" not in tar.getnames()
        assert tar.getmember("new").islnk() or tar.getmember("link").islnk()
    z("import", root / "flat.tar", "local:flat")
    z("rm", cid)
    z("gc")
    for tag in ("local:snapshot", "local:flat"):
        check = 'test ! -e /gone; test ! -e /dir/hidden; test /new -ef /link; /bin/busybox cat /old /dir/after /mounted'
        assert z("run", "--rm", *flags, tag, busy, "sh", "-ec", check) == b"changed\nnewer\ntemporary view"
    assert z("save", "base:fs") == orig
    assert z("run", "--rm", *flags, "base:fs", busy, "cat", "/old", "/gone", "/dir/hidden") == b"beforewhiteoutlower"
    assert json.loads(z("image", "inspect", "base:fs"))["diff_ids"] == ["sha256:" + hashlib.sha256(fs.read_bytes()).hexdigest()]

    source = root / "bind"
    source.mkdir()
    (source / "private").write_text("outside")
    live = z("run", "-d", *flags, "-v", str(source) + ":/data", "base:fs", busy, "sleep", "45").decode().strip()
    try:
        z("cp", src, live + ":/writable")
        z("cp", live + ":/writable", root / "live-copy")
        assert (root / "live-copy").read_bytes() == src.read_bytes()
        for args in ((live + ":/data/private", root / "bad"), (src, live + ":/data/file"),
                     (live + ":/proc/version", root / "bad")):
            assert b"MountedPath" in z("cp", *args, fail=True)
        assert not (source / "file").exists()
        z("commit", live, fail=True)
    finally:
        z("rm", "-f", live)
    ro = z("create", *flags, "--read-only", "base:fs", busy, "true").decode().strip()
    assert b"ReadOnlyContainer" in z("cp", src, ro + ":/bad", fail=True)
    view = Path(z("mount", "--timeout=1", ro).decode().strip())
    assert os.statvfs(view).f_flag & os.ST_RDONLY
    deadline = time.monotonic() + 4
    while view.exists() and time.monotonic() < deadline:
        time.sleep(.05)
    assert not view.exists()
    z("rm", ro)


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for key, sub in (("RUNTIME_DIR", "runtime"), ("DATA_HOME", "data"),
                     ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        os.environ["XDG_" + key] = str(root / sub)
    exercise(root)
print("Filesystem copies, read-only views, whiteouts, hard links, xattrs and snapshots passed")
