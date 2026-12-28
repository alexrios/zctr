"""Opt-in Linux service acceptance tests. Use a regular user with subuids."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

binary = str(Path(sys.argv[1]).resolve())


def cli(*args, status=0, timeout=120):
    p = subprocess.run([binary, *args], capture_output=True, timeout=timeout, text=True)
    if p.returncode != status:
        raise AssertionError((args[0], p.returncode, p.stderr[-1000:]))
    return p.stdout.strip()


def inspect(name):
    return json.loads(cli("inspect", name))


def published(name, port):
    host, number = cli("port", name, port).rsplit(":", 1)
    assert host == "127.0.0.1"
    return host, int(number)


def wait_exec(name, args, match):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        state = inspect(name)
        assert state["state"] == "running", (name, state["state"], state["reason"], state["exit_code"])
        result = subprocess.run([binary, "exec", name, *args], timeout=10, capture_output=True, text=True)
        if result.returncode == 0 and match in result.stdout:
            return
        time.sleep(.15)
    raise AssertionError(f"{name} was not ready after 60 seconds")


@contextmanager
def container(name, *args):
    cid = cli("run", "--pull=never", "-d", "--name", name, *args)
    try:
        yield cid
    finally:
        cli("rm", "-f", cid)


def web():
    with container("web", "-p", "127.0.0.1::80", "nginx:alpine") as cid:
        host, port = published(cid, "80")
        request = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        deadline = time.monotonic() + 10
        while True:
            try:
                with request.open(f"http://{host}:{port}/", timeout=3) as response:
                    assert b"Welcome to nginx!" in response.read(16384)
                break
            except OSError:
                assert time.monotonic() < deadline
                time.sleep(.1)
        assert "GET / HTTP" in cli("logs", "web")
        proc = subprocess.run([binary, "exec", "web", "nginx", "-v"],
                              timeout=10, capture_output=True, text=True, check=True)
        assert "nginx/" in proc.stderr
        cli("stop", "web")
        assert inspect(cid)["exit_code"] == 0
        print("B: nginx HTTP, exec, logs and graceful stop passed", proc.stderr.strip(), flush=True)


def database(temp):
    env = temp / "postgres.env"
    env.write_text("POSTGRES_PASSWORD=temporary-test-password\n")
    env.chmod(0o600)
    cli("volume", "create", "pgdata")
    args = ("--env-file", str(env), "-v", "pgdata:/var/lib/postgresql/data",
            "-p", "127.0.0.1::5432", "postgres:17")

    def ready():
        wait_exec("postgres", ["pg_isready", "-h", "127.0.0.1", "-U", "postgres"], "accepting connections")
        with socket.create_connection(published("postgres", "5432"), timeout=5):
            pass

    def sql(db, stmt):
        return cli("exec", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-U", "postgres", "-At", "-d", db, "-c", stmt)

    def verify():
        assert sql("durable", "SELECT value FROM notes WHERE id=1") == "retained"

    with container("postgres", *args) as first:
        ready()
        assert "temporary-test-password" not in cli("inspect", first)
        sql("postgres", "CREATE DATABASE durable")
        sql("durable", "CREATE TABLE notes(id integer, value text); INSERT INTO notes VALUES(1,'retained')")
        verify()
        cli("restart", first)
        ready()
        verify()
        cli("stop", first)
        cli("volume", "rm", "pgdata", status=125)
        assert "pgdata" not in cli("volume", "prune").splitlines()
    with container("postgres", *args) as second:
        assert first != second
        ready()
        verify()
        cli("stop", second)
    cli("volume", "rm", "pgdata")
    print("C: PostgreSQL 17 retained the SQL row across restart and recreation", flush=True)


def limits():
    with container("limited", "--memory", "256m", "--cpus", "0.5", "--pids-limit", "128",
                   "--memory-swap", "384m", "--cpu-shares", "1024",
                   "--ulimit", "nofile=1024:1024", "alpine", "sleep", "300") as cid:
        pid = inspect(cid)["pid"]
        path = Path("/sys/fs/cgroup" + Path(f"/proc/{pid}/cgroup").read_text().strip().split("::")[1])
        assert path.parent.name == "zctr-" + cid
        effective = [(path / f).read_text().strip() for f in ("memory.max", "cpu.max", "pids.max")]
        assert effective == ["268435456", "50000 100000", "128"], effective
        assert (path / "memory.swap.max").read_text().strip() == "134217728"
        assert (path / "cpu.weight").read_text().strip() == "39"
        cpuset = "cpuset" in (path.parent / "cgroup.controllers").read_text().split()
        assert cli("exec", cid, "sh", "-c", "ulimit -n") == "1024"
        assert cli("exec", cid, "cat", "/proc/self/cgroup").endswith("/" + path.parent.name + "/payload")
        assert json.loads(cli("stats", "--json", cid))["pids"] == 1
        assert "sleep" in cli("top", cid)
        cli("pause", cid)
        assert "frozen 1" in (path / "cgroup.events").read_text()
        cli("unpause", cid)
        assert "frozen 0" in (path / "cgroup.events").read_text()
    assert not path.parent.exists()
    core = str(min(os.sched_getaffinity(0)))
    if cpuset:
        node = (path.parent.parent / "cpuset.mems.effective").read_text().strip().split(",")[0].split("-")[0]
        with container("pinned", "--network=none", "--cpuset-cpus", f"{core},{core}",
                       "--cpuset-mems", node, "alpine", "sleep", "30") as cid:
            pinned_pid = inspect(cid)["pid"]
            pinned_cg = Path("/sys/fs/cgroup" + Path(f"/proc/{pinned_pid}/cgroup").read_text().strip().split("::")[1])
            assert (pinned_cg / "cpuset.cpus").read_text().strip() == core
            assert (pinned_cg / "cpuset.mems").read_text().strip() == node
            assert os.sched_getaffinity(pinned_pid) == {int(core)}
        bad = subprocess.run([binary, "run", "--rm", "--network=none", "--pull=never",
                              "--cpuset-cpus", "4095", "alpine", "true"], capture_output=True, timeout=15)
        assert bad.returncode == 125
        print("D: effective CPU and memory-node affinity verified", flush=True)
    else:
        for flag, val in (("--cpuset-cpus", core), ("--cpuset-mems", "0")):
            result = subprocess.run([binary, "run", "--rm", "--network=none", "--pull=never",
                                     flag, val, "alpine", "true"], capture_output=True, timeout=15)
            assert result.returncode == 125 and b"CpuSetControllerNotDelegated" in result.stderr
        print("D: cpuset unavailable, verified explicit rejection", flush=True)
    with container("bounded", "--network=none", "--memory=16m", "--memory-swap=16m",
                   "alpine", "sh", "-c", "exec head -c 33554432 /dev/zero >/tmp/body") as cid:
        assert cli("wait", cid) == "137"
        state = inspect(cid)
        assert state["oom_killed"] and state["reason"] == "oom"
    print("D: effective cgroups", effective, "freeze, accounting, ulimit and OOM passed", flush=True)


def identities(temp):
    for name in ("alpine", "debian:stable-slim", "ubuntu:latest", "nginx:alpine", "redis:alpine", "postgres:17"):
        ref = cli("pull", name, timeout=300)
        assert cli("run", "--rm", "--userns=private", "--network=none", "--pull=never", "--entrypoint", "id", name, "-u") == "0"
        print(name, ref, flush=True)
    assert cli("run", "--rm", "--user", "nobody", "--group-add", "wheel", "alpine", "id", "-u") == "65534"
    assert "10" in cli("run", "--rm", "--user", "nobody", "--group-add", "wheel", "alpine", "id", "-G").split()
    assert cli("run", "--rm", "--userns=private", "alpine", "stat", "-c", "%u:%g", "/etc/shadow") == "0:42"
    bind = temp / "bind"
    bind.mkdir()
    cli("run", "--rm", "--userns=keep-id", "-v", f"{bind}:/work", "alpine",
        "sh", "-ec", "id -u >/work/owner; test $(stat -c %u /bin/busybox) = 0")
    assert int((bind / "owner").read_text()) == os.getuid() == (bind / "owner").stat().st_uid
    with container("redis", "redis:alpine"):
        wait_exec("redis", ["redis-cli", "ping"], "PONG")
        assert cli("exec", "redis", "redis-cli", "set", "key", "value") == "OK"
        assert cli("exec", "redis", "redis-cli", "get", "key") == "value"
        cli("stop", "redis")
    cli("volume", "prune")
    print("Subordinate mappings, named user, groups, keep-id, bind ownership and Redis passed", flush=True)


if "NoNewPrivs:\t1" in Path("/proc/self/status").read_text():
    raise SystemExit("The service suite needs an ordinary user session that permits the installed map helpers.")
with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory)
    for key, sub in (("RUNTIME_DIR", "runtime"), ("DATA_HOME", "data"),
                     ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        os.environ["XDG_" + key] = str(temp / sub)
    try:
        identities(temp)
        web()
        database(temp)
        limits()
        assert not list((temp / "runtime/zctr/containers").iterdir())
        assert not list((temp / "data/zctr/containers").iterdir())
        assert not cli("volume", "ls", "-q")
    finally:
        for bundle in (temp / "runtime/zctr/containers").glob("?" * 32):
            subprocess.run([binary, "rm", "-f", bundle.name], capture_output=True, timeout=15)
        subprocess.run([binary, "volume", "prune"], capture_output=True, timeout=60)
