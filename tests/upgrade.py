"""Exercise a cache and a running container made by the original zctr."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

if len(sys.argv) != 3:
    raise SystemExit("usage: upgrade.py CURRENT PREVIOUS")
new = Path(sys.argv[1]).resolve()
old = Path(sys.argv[2]).resolve()


def run(binary, *args, code=0):
    cmd = subprocess.run([binary, *args], capture_output=True, text=True, timeout=90)
    assert cmd.returncode == code, (args[:2], cmd.returncode, cmd.stderr[-800:])
    return cmd.stdout.strip() if code == 0 else cmd.stderr.strip()


def check(root):
    pinned = run(old, "pull", "alpine")
    version = run(old, "run", "--rm", "--pull=never", pinned, "cat", "/etc/alpine-release")
    layers = root / "cache/zctr/layers/v1"
    release, = layers.glob("*/rootfs/etc/alpine-release")
    before = release.stat()
    cid = run(old, "run", "-d", "--name", "legacy", "--pull=never", "alpine", "sh",
              "-ec", "echo legacy-ready; exec sleep 60")
    try:
        deadline = time.monotonic() + 6
        while "legacy-ready" not in run(old, "logs", cid):
            assert time.monotonic() < deadline
            time.sleep(.03)
        assert cid in run(new, "ps")
        assert run(new, "logs", "legacy") == "legacy-ready"
        print("Read previous container and log", flush=True)
        assert "layers=0" in run(new, "gc")
        assert run(new, "run", "--rm", "--pull=never", "--network=none", "alpine", "cat", "/etc/alpine-release") == version
        assert (release.stat().st_ino, release.stat().st_ctime_ns) == (before.st_ino, before.st_ctime_ns)
        print("Reused layer", pinned, version, flush=True)
        assert run(new, "stop", "-t", "0", "legacy") == cid
        assert "LegacyContainerNotRestartable" in run(new, "start", cid, code=125)
        assert run(new, "rm", cid) == cid
        assert not run(new, "ps", "-aq")
    finally:
        for path in (root / "runtime/zctr/containers").glob("?" * 32):
            for binary in (old, new):
                subprocess.run([binary, "rm", "-f", path.name], capture_output=True, timeout=15)


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    for k, part in (("RUNTIME_DIR", "runtime"), ("DATA_HOME", "data"),
                    ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        os.environ["XDG_" + k] = str(root / part)
    os.environ.pop("ZCTR_CONFIG", None)
    check(root)
print("Previous cache, running container, legacy log and cleanup passed")
