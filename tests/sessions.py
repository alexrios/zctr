"""Exercise terminal ownership and durable state through actual rootless crun."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

binary = str(Path(sys.argv[1]).resolve())


def command(*args, status=0, input=None):
    result = subprocess.run([binary, *args], input=input, text=True,
                            capture_output=True, timeout=15)
    assert result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
    return result.stdout.strip()


def dimensions(fd, height, width):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))


def expect(fd, match):
    deadline = time.monotonic() + 5
    data = b""
    while match not in data:
        assert select.select([fd], [], [], max(0, deadline - time.monotonic()))[0], (match, data)
        data += os.read(fd, 4096)
        assert len(data) < 65536
    return data


@contextmanager
def terminal(*args):
    master, slave = pty.openpty()
    try:
        dimensions(slave, 24, 79)
        before = termios.tcgetattr(slave)
        p = subprocess.Popen([binary, *args], stdin=slave, stdout=slave,
                             stderr=slave, start_new_session=True)
        try:
            yield master, slave, p
            assert termios.tcgetattr(slave) == before, "terminal not restored"
        finally:
            if p.poll() is None:
                p.kill()
                p.wait(timeout=5)
    finally:
        os.close(slave)
        os.close(master)


def interactive(*args, detach=False):
    with terminal(*args) as (master, slave, p):
        expect(master, b"# ")
        os.write(master, b"stty size\n")
        expect(master, b"24 79")
        dimensions(slave, 52, 120)
        p.send_signal(signal.SIGWINCH)
        deadline = time.monotonic() + 5
        while True:
            os.write(master, b"stty size\n")
            if b"52 120" in expect(master, b"# "):
                break
            assert time.monotonic() < deadline, "resize not forwarded"
        if detach:
            os.write(master, b"\x10\x11")
            assert p.wait(timeout=5) == 0
        else:
            os.write(master, b"exit 39\n")
            assert p.wait(timeout=5) == 39


def inspect():
    return json.loads(command("inspect", "worker"))


def check():
    local = ["--rootfs", str(root)]
    assert command("run", "-i", *local, "/bin/busybox", "cat", input="from stdin\n") == "from stdin"
    assert command("run", "-t", *local, "/bin/busybox", "tty").startswith("/dev/pts/")
    interactive("run", "--rm", "-it", *local, "/bin/sh")
    with terminal("run", "-it", "--rm", *local, "/bin/not-present") as (_, _, p):
        assert p.wait(timeout=5) == 125
    env = temp / "env"
    env.write_text("# precedence\nVALUE=file\nONLY_FILE=yes\nEMPTY=\n")
    opts = ["-e", "VALUE=cli", "--env-file", str(env), "-w", "/tmp", "--hostname", "session"]
    assert command("run", *opts, *local, "/bin/sh", "-c",
                   'echo "$VALUE:$ONLY_FILE:$EMPTY:$PWD:$(hostname):$1"', "sh", "--help") == "cli:yes::/tmp:session:--help"
    cid = command("create", "--name", "before", "-e", "A=original", *local, "/bin/busybox", "sleep", "120")
    assert json.loads(command("inspect", cid))["state"] == "created"
    command("rename", cid, "worker")
    with ThreadPoolExecutor(max_workers=5) as pool:
        def start(_):
            return subprocess.run([binary, "start", "worker"], capture_output=True, timeout=10).returncode
        assert sorted(pool.map(start, range(5))) == [0, 125, 125, 125, 125]
    state = inspect()
    assert state["id"] == cid and state["state"] == "running"
    assert command("exec", "-e", "B=extra", "-w", "/tmp", "worker", "sh", "-c",
                   'echo "$A:$B:$PWD"') == "original:extra:/tmp"
    interactive("exec", "-it", "worker", "sh")
    with terminal("exec", "-it", "worker", "sh") as (master, _, p):
        expect(master, b"# ")
        os.write(master, b"sh -c 'echo ready-$$; exec sleep 100'\n")
        expect(master, b"\r\nready-")
        os.write(master, b"\x03")
        expect(master, b"# ")
        os.write(master, b"exit 0\n")
        assert p.wait(timeout=5) == 0
    assert inspect()["pid"] == state["pid"]
    if (temp / "runtime/zctr/containers" / cid / "cgroup").exists():
        command("pause", cid)
        assert inspect()["state"] == "paused"
        command("unpause", cid)
    else:
        result = subprocess.run([binary, "pause", cid], capture_output=True, timeout=5)
        assert result.returncode == 125 and b"CgroupDelegationUnavailable" in result.stderr
        print("No delegated cgroup, verified the explicit pause error")
    command("kill", cid)
    assert command("wait", cid) == "137"
    assert inspect()["finished_at_ms"] >= state["started_at_ms"] >= state["created_at_ms"]
    shutil.rmtree(temp / "runtime")
    assert inspect()["state"] == "exited"
    command("start", cid)
    assert inspect()["pid"] != state["pid"]
    command("stop", "-t", "0", cid)
    assert inspect()["state"] == "stopped"
    # Claim the same persistent directory from two independent runtime roots.
    other = dict(os.environ, XDG_RUNTIME_DIR=str(temp / "other-runtime"))
    def alternate(*args, status=0):
        p = subprocess.run([binary, *args], text=True, capture_output=True, timeout=10, env=other)
        assert p.returncode == status, (args, p.returncode, p.stderr)
        return p.stdout if not status else p.stderr
    assert json.loads(alternate("inspect", cid))["state"] == "stopped"
    command("start", cid)
    assert "ActiveInAnotherSession" in alternate("start", cid, status=125)
    assert "ActiveInAnotherSession" in alternate("rm", "-f", cid, status=125)
    assert inspect()["state"] == "running"
    command("stop", "-t", "0", cid)
    assert alternate("start", cid).strip() == cid
    alternate("stop", "-t", "0", cid)
    alternate("rm", cid)
    assert cid not in command("ps", "-a")
    # A detached --rm run cleans its own files without a subsequent ps/gc.
    once = command("run", "-d", "--rm", *local, "/bin/sh", "-c", "sleep .4; exit 23")
    assert command("wait", once) == "23"
    deadline = time.monotonic() + 3
    while (temp / "runtime/zctr/containers" / once).exists():
        assert time.monotonic() < deadline
        time.sleep(.01)
    assert not (temp / "data/zctr/containers" / once).exists()
    shell = command("run", "-dit", "--name", "shell", *local, "/bin/sh")
    interactive("attach", shell, detach=True)
    assert command("exec", shell, "/bin/busybox", "echo", "alive") == "alive"
    interactive("attach", shell)
    assert command("wait", shell) == "39"
    command("rm", shell)
    assert not list((temp / "runtime/zctr/containers").iterdir())
    assert not list((temp / "data/zctr/containers").iterdir())


with tempfile.TemporaryDirectory() as work:
    temp = Path(work)
    for key, directory in (("RUNTIME_DIR", "runtime"), ("DATA_HOME", "data"),
                           ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        os.environ["XDG_" + key] = str(temp / directory)
    root = temp / "root"
    for sub in ("dev", "proc", "bin", "tmp"):
        (root / sub).mkdir(parents=True)
    shutil.copy(shutil.which("busybox"), root / "bin/busybox")
    for name in ("sh", "sleep", "stty", "hostname"):
        (root / "bin" / name).symlink_to("busybox")
    try:
        check()
    finally:
        for path in (temp / "runtime/zctr/containers").glob("?" * 32):
            subprocess.run([binary, "rm", "-f", path.name], timeout=10, capture_output=True)
print("Rootless terminal, exec, attach, restart and recovery tests passed")
