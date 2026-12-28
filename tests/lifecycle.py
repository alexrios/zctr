"""Exercise real rootless crun lifetimes without contacting a registry."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time


engine = str(Path(sys.argv[1]).resolve())


def cli(*args, error=None):
    p = subprocess.run([engine, *args], text=True, capture_output=True, timeout=10)
    assert p.returncode == (125 if error else 0), (args, p.returncode, p.stdout, p.stderr)
    if error:
        assert not p.stdout and p.stderr.strip().endswith("zctr: " + error), p.stderr
    return p.stdout.strip()


def rows(*flags):
    lines = cli("ps", *flags).splitlines()
    assert lines[0].split("\t") == ["CONTAINER ID", "NAME", "IMAGE", "STATUS", "PID"]
    return {row[1]: row for row in (line.split("\t") for line in lines[1:])}


def until(predicate):
    deadline = time.monotonic() + 5
    while not predicate():
        assert time.monotonic() < deadline, "timed out waiting for the runtime"
        time.sleep(.01)


def launch(name, *command, flags=(), error=None):
    return cli("run", "--detach", "--name", name, *flags, "--rootfs", str(root),
               "/bin/busybox", *command, error=error)


def logs(*args):
    p = subprocess.run([engine, "logs", *args], check=True, capture_output=True, timeout=5)
    assert not p.stderr, p.stderr
    return p.stdout


@contextmanager
def follow(target):
    with subprocess.Popen([engine, "logs", "-f", target], bufsize=0,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
        try:
            yield p
        finally:
            if p.poll() is None:
                p.kill()


def read_exact(pipe, size):
    data = b""
    while len(data) < size:
        assert select.select([pipe], [], [], 5)[0], "timed out following output"
        block = pipe.read(size - len(data))
        assert block, "follower exited early"
        data += block
    return data



def test_log_view():
    ident = launch("structured", "sh", "-ec", r"""
        printf 'one\ntwo\n'
        /bin/busybox sleep .08
        printf 'three\n' >&2
        /bin/busybox sleep .08
        printf 'four'
    """)
    assert cli("wait", ident) == "0"
    assert logs("--tail", "2", ident) == b"three\nfour"
    assert logs(ident, "--tail=0") == b""
    assert logs("--stream=stderr", ident) == b"three\n"
    assert logs("--stream", "stdout", "-n2", ident) == b"two\nfour"
    records = [json.loads(row) for row in logs("--json", ident).splitlines()]
    assert [r["log"] for r in records] == ["one\n", "two\n", "three\n", "four"]
    assert [r["stream"] for r in records] == ["stdout", "stdout", "stderr", "stdout"]
    assert records[-1]["partial"]
    at = records[2]["time"]
    assert logs("--until", at, ident) == b"one\ntwo\n"
    assert logs("--since", at, ident) == b"three\nfour"
    assert logs("--since", "1m", ident) == logs(ident)
    assert logs("--timestamps", "--tail", "2", ident).startswith(at.encode() + b" three\n")
    cli("logs", "--since", "2025-02-29T10:00:00Z", ident, error="InvalidTimestamp")
    index = bundles / ident / "log.meta"
    assert index.stat().st_mode & 0o777 == 0o600
    index.unlink()
    assert logs(ident, "--tail=1") == b"four"
    cli("rm", ident)

    ident = launch("encoding", "sh", "-ec", r"printf '\377\000'", flags=("--log-max-size=2", "--log-max-files=1"))
    record = json.loads(logs("-f", "--json", ident))
    assert record["encoding"] == "base64" and record["log"] == "/wA="
    assert (bundles / ident / "log.meta").stat().st_size <= 8 + 2 * 32
    cli("rm", ident)
    ident = launch("silent", "sh", "-ec", "echo message; exit 42", flags=("--log-driver=none",))
    assert cli("wait", ident) == "42"
    assert not list((bundles / ident).glob("output.log*"))
    cli("logs", ident, error="LogsUnavailable")
    cli("rm", ident)

    ident = launch("until", "sleep", "10")
    start = time.monotonic()
    assert logs("-f", "--until", str(time.time() + .25), ident) == b""
    assert .15 < time.monotonic() - start < 2
    cli("rm", "-f", ident)


def test_logs():
    cli("logs", "missing", error="ContainerNotFound")
    ident = launch("stream", "sh", "-ec", r"""
        trap 'printf "last\000byte" >&2; exit 0' TERM
        printf "one\n"
        printf "two" >&2
        while [ ! -e /advance ]; do /bin/busybox sleep .02; done
        printf "live"
        while :; do /bin/busybox sleep .02; done
    """)
    initial = b"one\ntwo"
    until(lambda: logs("stream") == initial)
    assert (bundles / ident / "output.log").stat().st_mode & 0o777 == 0o600
    with follow(ident[:12]) as p:
        assert read_exact(p.stdout, len(initial)) == initial
        # A downstream reader can disconnect while the container is quiet.
        p.stdout.close()
        assert p.wait(timeout=3) == 0
    assert "stream" in rows()
    with follow("stream") as p:
        assert read_exact(p.stdout, len(initial)) == initial
        (root / "advance").touch()
        assert read_exact(p.stdout, 4) == b"live"
        assert p.poll() is None
        assert cli("stop", ident) == ident
        assert p.communicate(timeout=5) == (b"last\0byte", b"")
        assert p.returncode == 0
    (bundles / ident / "runtime.log").write_text("runtime diagnostic")
    assert logs(ident) == logs("--follow", "stream") == initial + b"livelast\0byte"
    output = bundles / ident / "output.log"
    output.unlink()
    os.mkfifo(output)
    cli("logs", ident, error="InvalidLog")
    output.unlink()
    output.symlink_to("config.json")
    cli("logs", ident, error="InvalidLog")
    cli("rm", ident)
    cli("logs", ident, error="ContainerNotFound")

    # A slow follower must finish reading the original bytes after auto-removal,
    # even when a different container has already taken the same name.
    size = 1024 * 1024 + 19
    ident = launch("reuse", "sh", "-ec",
                   f"/bin/busybox head -c {size} /dev/zero; printf end >&2; exec /bin/busybox sleep 60",
                   flags=("--rm",))
    until(lambda: (bundles / ident / "output.log").stat().st_size == size + 3)
    with follow("reuse") as p:
        assert read_exact(p.stdout, 1) == b"\0"
        assert cli("stop", "-t", "0", ident) == ident
        assert not (bundles / ident).exists()
        new_id = launch("reuse", "sh", "-c", "printf replacement >&2")
        assert logs("-f", "reuse") == b"replacement"
        assert p.communicate(timeout=5) == (bytes(size - 1) + b"end", b"")
        assert p.returncode == 0
    cli("rm", new_id)


def retained(data, size, count):
    chunks = [data[n:n + size] for n in range(0, len(data), size)]
    return b"".join(chunks[-count:])


def check_files(ident, size, count, expected):
    files = list((bundles / ident).glob("output.log*"))
    assert len(files) == count
    assert all(f.stat().st_mode & 0o777 == 0o600 for f in files)
    assert all(f.stat().st_size <= size for f in files)
    assert sum(f.stat().st_size for f in files) == len(expected)
    assert logs(ident) == expected


def test_rotation():
    for size in ("0", "-1", "1.5k", "10junk", "18446744073709551615G"):
        launch("bad", "true", flags=("--log-max-size", size), error="InvalidLogSize")
    for count in ("0", "33", "n"):
        launch("bad", "true", flags=("--log-max-files=" + count,), error="InvalidLogFiles")
    cli("run", "--log-max-size=1k", "--rootfs", str(root), "/bin/busybox", "true",
        error="LogOptionsRequireDetach")
    assert not list(bundles.iterdir())

    # Include exact boundaries, a single file, and one burst far larger
    # than the whole budget. Content spans all possible byte values.
    for length, count in ((0, 1), (1024, 1), (1025, 1), (3072, 3), (3073, 3), (1024001, 2)):
        payload = (bytes(range(256)) * (length // 256 + 1))[:length]
        (root / "payload").write_bytes(payload)
        ident = launch("burst", "cat", "/payload", flags=("--log-max-size=1KiB", "--log-max-files", str(count)))
        expected = retained(payload, 1024, count)
        until(lambda: rows("-a")["burst"][3] == "exited")
        assert logs("-f", ident) == expected
        check_files(ident, 1024, count, expected)
        cli("rm", ident)

    # Feed the next record only after both followers consumed the last.
    # Each one must see every byte even as its original file is reused.
    os.mkfifo(root / "input")
    fd = os.open(root / "input", os.O_RDWR)
    try:
        ident = launch("rotate", "sh", "-ec", r"""
            printf ready
            while read -r msg; do printf "%s:" "$msg"; printf "E\n" >&2; done </input
            printf tail >&2
        """, flags=("--log-max-size", "17", "--log-max-files=3"))
        history = b"ready"
        with follow("rotate") as first, follow(ident[:12]) as second:
            for p in (first, second):
                assert read_exact(p.stdout, len(history)) == history
            for number in range(32):
                os.write(fd, f"{number:04d}\n".encode())
                record = f"{number:04d}:E\n".encode()
                history += record
                for p in (first, second):
                    assert read_exact(p.stdout, len(record)) == record
                if number % 5 == 0:
                    check_files(ident, 17, 3, retained(history, 17, 3))
            os.close(fd)
            fd = None
            for p in (first, second):
                assert p.communicate(timeout=5) == (b"tail", b"")
                assert p.returncode == 0
        check_files(ident, 17, 3, retained(history + b"tail", 17, 3))
        cli("rm", ident)
    finally:
        if fd is not None:
            os.close(fd)


def test_slow_follower():
    # Exhaust the reader's output pipe, then replace every retained slot.
    # A blocked consumer must neither stop rotation nor pin old log files.
    size = 128 * 1024
    prefix = b"p" * (size * 2)
    body = b"b" * (size * 8) + b"last"
    (root / "prefix").write_bytes(prefix)
    (root / "body").write_bytes(body)
    ident = launch("slow", "sh", "-ec", """
        /bin/busybox cat /prefix
        while [ ! -e /go ]; do /bin/busybox sleep .01; done
        /bin/busybox cat /body
    """, flags=("--log-max-size=128k", "--log-max-files=3"))
    until(lambda: logs(ident) == prefix)
    before = tree_inodes(ident)
    with follow("slow") as p:
        head = read_exact(p.stdout, 1)
        (root / "go").touch()
        until(lambda: rows("-a")["slow"][3] == "exited")
        suffix = retained(prefix + body, size, 3)
        check_files(ident, size, 3, suffix)
        assert before == tree_inodes(ident)
        rest, err = p.communicate(timeout=5)
        actual = head + rest
        missed = len(prefix) + len(body) - len(actual)
        assert missed > 0 and p.returncode == 0
        assert err == f"zctr: log rotation skipped {missed} bytes\n".encode()
        assert actual == prefix[:len(actual) - len(suffix)] + suffix
    cli("rm", ident)


def tree_inodes(ident):
    return {p.name: p.stat().st_ino for p in (bundles / ident).glob("output.log*")}


def test_detached():
    assert not rows("--all")
    bundles.parent.chmod(0o755)
    try:
        cli("ps", error="UnsafeRuntimeDirectory")
    finally:
        bundles.parent.chmod(0o700)
    launch("../bad", "true", error="InvalidContainerName")
    cli("run", "-d", "--rootfs", str(root), "/bin/missing", error="ContainerStartFailed")
    assert not rows("-a")
    # Hold a shell with a real TERM handler. The detached streams must not
    # keep the caller's capture pipes open.
    ident = launch("graceful", "sh", "-ec",
                   'trap "exit 0" TERM; while :; do /bin/busybox sleep .02; done')
    assert re.fullmatch("[0-9a-f]{32}", ident)
    row = rows()["graceful"]
    assert row[:4] == [ident, "graceful", "--rootfs", "running"]
    process = Path("/proc") / row[4]
    assert (process / "uid_map").read_text().split() == ["0", str(os.getuid()), "1"]
    assert (process / "gid_map").read_text().split() == ["0", str(os.getgid()), "1"]
    def caught():
        status = dict(line.split(":", 1) for line in (process / "status").read_text().splitlines())
        assert int(status["CapEff"], 16) == 0 and int(status["NoNewPrivs"]) == 1
        return int(status["SigCgt"], 16) & (1 << (signal.SIGTERM - 1))
    until(caught)
    launch("graceful", "true", error="ContainerNameInUse")
    cli("rm", ident, error="ContainerRunning")

    # A stale PID file must never redirect a stop signal to another process.
    pidfile = bundles / ident / "pid"
    saved = pidfile.read_bytes()
    with subprocess.Popen(["sleep", "30"]) as unrelated:
        try:
            pidfile.write_text(str(unrelated.pid))
            cli("stop", "-t", "0", ident, error="ContainerIdentityMismatch")
            assert unrelated.poll() is None
        finally:
            pidfile.write_bytes(saved)
            unrelated.terminate()

    start = time.monotonic()
    assert cli("stop", "--time=3", ident[:12]) == ident
    assert time.monotonic() - start < 2
    assert not process.exists() and not rows()
    assert rows("-a")["graceful"][3:] == ["exited", "-"]
    launch("graceful", "true", error="ContainerNameInUse")
    assert cli("stop", ident) == ident
    assert cli("rm", "graceful") == ident
    cli("rm", ident, error="ContainerNotFound")
    assert not (bundles / ident).exists()

    short = launch("short", "sh", "-c", "exit 42")
    until(lambda: rows("-a")["short"][3] == "exited")
    assert cli("rm", short[:8]) == short
    launch("temporary", "true", flags=("--rm",))
    until(lambda: "temporary" not in rows("-a"))
    assert not list(bundles.iterdir())


def test_conflicts():
    def start(_):
        return subprocess.run([engine, "run", "-d", "--name=race", "--rootfs",
                               str(root), "/bin/busybox", "sleep", "60"],
                              capture_output=True, text=True, timeout=10)
    with ThreadPoolExecutor(max_workers=6) as pool:
        results = list(pool.map(start, range(6)))
    assert sorted(p.returncode for p in results) == [0] + [125] * 5
    assert all("ContainerNameInUse" in p.stderr for p in results if p.returncode)
    ident = rows()["race"][0]
    assert cli("rm", "--force", "race") == ident
    assert not rows("-a")
    # PID 1 ignores unhandled TERM. A bounded grace period must escalate.
    ident = launch("timeout", "sleep", "60", flags=("--rm",))
    start = time.monotonic()
    assert cli("stop", "-t", "1", "timeout") == ident
    assert .9 <= time.monotonic() - start < 4
    assert not (bundles / ident).exists()


def test_foreground():
    cache = home / "cache/zctr"
    cache.mkdir(parents=True)
    lock = os.open(cache, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        cli("run", "--rootfs", str(root), "/bin/busybox", "true")
    finally:
        os.close(lock)
    args = [engine, "run", "--name", "attached", "--rootfs", str(root),
            "/bin/busybox", "sh", "-c", "echo ready; read -r reply"]
    with subprocess.Popen(args, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
        assert select.select([p.stdout], [], [], 10)[0]
        assert p.stdout.readline() == "ready\n"
        until(lambda: rows()["attached"][3] == "running")
        cli("logs", "attached", error="LogsUnavailable")
        cli("stop", "--time", "0", "attached")
        assert p.wait(timeout=5) == 137
    assert not rows("-a")


with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    os.environ["XDG_RUNTIME_DIR"] = str(home / "runtime with spaces")
    os.environ["XDG_DATA_HOME"] = str(Path(os.environ["XDG_RUNTIME_DIR"]).parent / "data")
    os.environ["XDG_CONFIG_HOME"] = str(Path(os.environ["XDG_RUNTIME_DIR"]).parent / "config")
    os.environ["XDG_CACHE_HOME"] = str(home / "cache")
    bundles = Path(os.environ["XDG_RUNTIME_DIR"]) / "zctr/containers"
    root = home / "rootfs"
    for part in ("bin", "dev", "proc", "tmp"):
        (root / part).mkdir(parents=True)
    shutil.copy(shutil.which("busybox"), root / "bin/busybox")
    try:
        test_detached()
        test_logs()
        test_log_view()
        test_rotation()
        test_slow_follower()
        test_conflicts()
        test_foreground()
        assert not list(bundles.iterdir())
        assert (root / "bin/busybox").exists()
    finally:
        for path in bundles.glob("?" * 32):
            subprocess.run([engine, "rm", "-f", path.name], timeout=10, capture_output=True)
print("Rootless container lifecycle tests passed")
