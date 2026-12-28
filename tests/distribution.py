"""Offline image creation, archive interoperability, safety and ref recovery."""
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

binary = str(Path(sys.argv[1]).resolve())


def cli(*args, status=0, data=None):
    result = subprocess.run([binary, *args], timeout=30, input=data, capture_output=True)
    assert result.returncode == status, (args, result.returncode, result.stderr[-500:])
    return result.stdout


def put(tar, path, data):
    info = tarfile.TarInfo(path)
    info.mode, info.size = 0o755, len(data)
    tar.addfile(info, io.BytesIO(data))


def verify(tag):
    assert cli("run", "--rm", "--network=none", "--pull=never", tag, "/bin/busybox", "cat", "/value") == b"saved\n"
    return json.loads(cli("image", "inspect", tag))


def exercise(root):
    fs = root / "fs.tar"
    with tarfile.open(fs, "w") as tar:
        put(tar, "bin/busybox", Path(shutil.which("busybox")).read_bytes())
        put(tar, "value", b"saved\n")
    cli("import", "-", "local:one", data=fs.read_bytes())
    original = verify("local:one")
    assert original["diff_ids"] == ["sha256:" + hashlib.sha256(fs.read_bytes()).hexdigest()]
    cli("tag", "local:one", "local:two")
    cli("rmi", "local:one")
    assert json.loads(cli("history", "--json", "local:two"))[0]["created_by"] == "zctr import"
    archive = cli("save", "local:two")
    assert cli("save", "local:two") == archive
    directory = root / "layout"
    docker = root / "docker.tar"
    cli("save", "--format=oci-dir", "-o", directory, "local:two")
    cli("save", "--format=docker", "--output", docker, "local:two")
    with tarfile.open(docker) as tar:
        manifest = json.load(tar.extractfile("manifest.json"))[0]
        assert tar.extractfile(manifest["Layers"][0]).read() == fs.read_bytes()
    assert json.loads((directory / "oci-layout").read_text())["imageLayoutVersion"] == "1.0.0"
    cli("rmi", "local:two")
    cli("gc")
    for path in ("-", docker, directory):
        cli("load", "-i", path, data=archive if path == "-" else None)
        loaded = verify("local:two")
        assert loaded["config_digest"] == original["config_digest"]
        assert loaded["diff_ids"] == original["diff_ids"]
        cli("rmi", "local:two")
        cli("gc")

    # Failed loads must not replace an existing tag or trust named paths.
    cli("load", "--name", "good", "-i", directory)
    layer = directory / "blobs/sha256" / original["layers"][0]["digest"][7:]
    with layer.open("r+b") as bad:
        bad.write(b"X")
    cli("load", "--name", "good", directory, status=125)
    assert verify("good")["digest"] == original["digest"]
    layer.unlink()
    layer.symlink_to(fs)
    cli("load", "--name", "bad", directory, status=125)
    for name in ("../escape", str(root / "escape"), "nested/../../escape"):
        bad = io.BytesIO()
        with tarfile.open(fileobj=bad, mode="w") as tar:
            put(tar, name, b"outside")
        cli("load", "--name", "bad", data=bad.getvalue(), status=125)
        cli("import", "-", "bad", data=bad.getvalue(), status=125)
        assert not (root / "escape").exists()
    assert b"/bad:" not in cli("images")
    cli("rmi", "good")
    cli("gc")
    assert len(cli("images").splitlines()) == 1


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for key, sub in (("RUNTIME_DIR", "runtime"), ("DATA_HOME", "data"),
                     ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        os.environ["XDG_" + key] = str(root / sub)
    exercise(root)
print("OCI layout, tar, Docker archive, import, tag integrity and failed load recovery passed")
