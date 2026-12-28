"""Check isolation defaults and reconcile a lost detached supervisor."""
from contextlib import ExitStack
import io
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile

binary = Path(sys.argv[1]).resolve()
tag = "local/recovery:v1"
busybox = "/bin/busybox"
single = ("--pull=never", "--userns=single")


def run(*args, expect=0, fds=()):
    proc = subprocess.run([binary, *args], text=True, timeout=25, pass_fds=fds,
                          capture_output=True)
    assert proc.returncode == expect, (args[:2], proc.returncode, proc.stderr[-500:])
    return proc.stdout.strip() if not expect else proc.stderr.strip()


def status(cid):
    return json.loads(run("inspect", cid))


def prepare(root):
    path = root / "image.tar"
    body = Path(shutil.which("busybox")).read_bytes()
    with tarfile.open(path, "w") as tar:
        member = tarfile.TarInfo("bin/busybox")
        member.size = len(body)
        member.mode = 0o755
        tar.addfile(member, io.BytesIO(body))
    run("import", path, tag)


def defaults(root):
    args = ("run", "--rm", *single, "--network=none")
    probe = """
        /bin/busybox grep -E '^(NoNewPrivs|Seccomp|CapEff|CapBnd|CapAmb):' /proc/self/status
        /bin/busybox awk '$5 == "/proc/sys" && $6 ~ /^ro,/ { print "sys:ro" }' /proc/self/mountinfo
        /bin/busybox awk '$5 == "/proc/irq" && $6 ~ /^ro,/ { print "irq:ro" }' /proc/self/mountinfo
        /bin/busybox awk '$5 == "/proc/kcore" { print "kcore:masked" }' /proc/self/mountinfo
        /bin/busybox awk '$5 == "/proc/keys" { print "keys:masked" }' /proc/self/mountinfo
        for file in /proc/self/fd/*; do /bin/busybox readlink "$file" || true; done
    """
    with (root / "private-host-descriptor").open("w") as fd:
        lines = run(*args, tag, busybox, "sh", "-ec", probe, fds=(fd.fileno(),))
    assert "private-host-descriptor" not in lines
    assert "sys:ro" in lines and "irq:ro" in lines and "kcore:masked" in lines and "keys:masked" in lines, lines
    assert "NoNewPrivs:\t1" in lines and "Seccomp:\t2" in lines, lines
    for key in ("CapEff", "CapBnd", "CapAmb"):
        assert key + ":\t0000000000000000" in lines, lines
    assert "Operation not permitted" in run(*args, tag, busybox, "unshare", "-U", "true", expect=1)
    cap = run(*args, "--cap-drop=ALL", "--cap-add=CHOWN", tag, busybox, "grep", "^CapEff:", "/proc/self/status")
    assert int(cap.split()[1], 16) == 1
    assert "InvalidCapability" in run(*args, "--cap-add=INVALID", tag, busybox, "true", expect=125)
    run(*args, "--tmpfs=/proc/sys", tag, busybox, "true", expect=125)
    run(*args, tag, "/nonexistent-binary", expect=125)
    assert not list((root / "cache/zctr/leases").iterdir())

    # Verify exec also closes host/config descriptors and enforces seccomp + NoNewPrivs.
    cid = run("run", "-d", *single, "--network=none", "-e", "SECRET_ENV=canary", tag, busybox, "sleep", "30")
    try:
        with (root / "exec-host-descriptor").open("w") as fd:
            exec_out = run("exec", "-e", "EXEC_ENV=canary2", cid, busybox, "sh", "-ec", probe, fds=(fd.fileno(),))
        assert "exec-host-descriptor" not in exec_out and "zctr-exec" not in exec_out, exec_out
        assert "NoNewPrivs:\t1" in exec_out and "Seccomp:\t2" in exec_out, exec_out
        for key in ("CapEff", "CapBnd", "CapAmb"):
            assert key + ":\t0000000000000000" in exec_out, exec_out
        assert "Operation not permitted" in run("exec", cid, busybox, "unshare", "-U", "true", expect=1)
    finally:
        run("rm", "-f", cid)

    # Engine-owned cache and data metadata must stay private (mode & 0o077 == 0).
    for store_root in (root / "cache/zctr", root / "data/zctr", root / "runtime/zctr"):
        assert store_root.stat().st_mode & 0o077 == 0
        for item in store_root.rglob("*"):
            if "rootfs" in item.parts:
                continue
            assert not item.lstat().st_mode & 0o077, (item, oct(item.lstat().st_mode))
    world_cache = root / "world-cache"
    (world_cache / "zctr").mkdir(parents=True)
    (world_cache / "zctr").chmod(0o777)
    bad_env = dict(os.environ, XDG_CACHE_HOME=str(world_cache))
    bad = subprocess.run([binary, "images"], env=bad_env, capture_output=True, text=True, timeout=10)
    assert bad.returncode == 125 and "UnsafeRuntimeDirectory" in bad.stderr
    assert run("ps", "-aq") == ""


def parent(pid):
    status = Path(f"/proc/{pid}/status").read_text().splitlines()
    return int(next(line.split()[1] for line in status if line.startswith("PPid:")))


def watch(pid, stack):
    fd = os.pidfd_open(pid)
    stack.callback(os.close, fd)
    return fd


def waiting():
    # A long-running wait must not keep re-reading the entire environment.
    cid = run("run", "-d", *single, "--network=none", "-e", "DATA=" + "x" * 49152,
              tag, busybox, "sleep", "12")
    with subprocess.Popen([binary, "wait", cid], stdout=subprocess.PIPE, text=True) as waiter:
        def bytes_read():
            data = Path(f"/proc/{waiter.pid}/io").read_text().splitlines()
            return int(next(v.split()[1] for v in data if v.startswith("rchar:")))
        try:
            assert not select.select([waiter.stdout], [], [], .25)[0]
            before = bytes_read()
            assert not select.select([waiter.stdout], [], [], .5)[0]
            assert bytes_read() - before < 256 * 1024
        finally:
            run("stop", "-t", "0", cid)
        assert waiter.communicate(timeout=5)[0].strip() == "137"
        assert waiter.returncode == 0
    run("rm", cid)


def crash(root):
    cid = run("run", "-d", *single, "--name=lost", "--network=pasta",
              "--health-cmd=/bin/busybox true", "--health-interval=30s",
              tag, busybox, "sleep", "90")
    bundle = root / "runtime/zctr/containers" / cid
    state = root / "data/zctr/containers" / cid
    record = bundle / "cgroup"
    group = Path(record.read_text()) if record.exists() else None
    with ExitStack() as stack:
        for path in (bundle, state, bundle / "config.json", state / "definition.json"):
            assert path.stat().st_uid == os.getuid() and not path.stat().st_mode & 0o077
        run("exec", cid, busybox, "sh", "-ec", "echo retained > /state")
        pid = status(cid)["pid"]
        workload = watch(pid, stack)
        supervisor = parent(pid)
        if Path(f"/proc/{supervisor}/comm").read_text().strip() == "crun":
            supervisor = parent(supervisor)
        owner = watch(supervisor, stack)
        proc = Path(f"/proc/{supervisor}")
        assert (proc / "comm").read_text().strip() == "zctr-watch"
        assert (proc / "cwd").samefile(bundle) and (proc / "exe").samefile(binary)
        pasta = watch(int((bundle / "pasta.pid").read_text()), stack)
        children = [int(v) for v in (proc / f"task/{supervisor}/children").read_text().split()]
        timers = [watch(p, stack) for p in children if b"__health" in Path(f"/proc/{p}/cmdline").read_bytes().split(b"\0")]
        assert len(timers) == 1
        signal.pidfd_send_signal(owner, signal.SIGKILL)
        for fd in (owner, pasta, *timers):
            assert select.select([fd], [], [], 5)[0], "helper outlived its supervisor"
        run("rmi", tag)
        assert "Reclaimed 0 bytes" in run("gc")
        assert (root / "cache/zctr/leases" / cid).is_file()
        if not select.select([workload], [], [], .1)[0]:
            assert status(cid)["pid"] == pid
            assert "ContainerRunning" in run("rm", cid, expect=125)
            run("stop", "-t", "0", cid)
        assert select.select([workload], [], [], 5)[0]
    lost = status(cid)
    assert lost["state"] == "exited" and lost["reason"] == "runtime-lost", lost
    assert "ExitCodeUnavailable" in run("wait", cid, expect=125)
    # Simulate a new login with no surviving runtime directory.
    shutil.rmtree(bundle)
    assert run("start", cid) == cid
    assert run("exec", "lost", busybox, "cat", "/state") == "retained"
    run("rm", "-f", cid)
    assert "active=0" in run("gc")
    assert not bundle.exists() and not state.exists()
    assert group is None or not group.exists()
    assert not list((root / "cache/zctr/leases").iterdir())


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for key, part in (("RUNTIME_DIR", "runtime"), ("CONFIG_HOME", "config"),
                      ("CACHE_HOME", "cache"), ("DATA_HOME", "data")):
        os.environ["XDG_" + key] = str(root / part)
    os.environ.pop("ZCTR_CONFIG", None)
    try:
        prepare(root)
        defaults(root)
        waiting()
        crash(root)
    finally:
        for bundle in (root / "runtime/zctr/containers").glob("?" * 32):
            subprocess.run([binary, "rm", "-f", bundle.name], capture_output=True, timeout=15)
print("Capability and path defaults, descriptor closure, supervisor loss, lease retention and restart passed")
