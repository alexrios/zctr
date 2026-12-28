"""Unprivileged health, restart, event and user-unit acceptance tests."""
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
bb = "/bin/busybox"
common = ("--network=none", "--userns=single", "--pull=never")
owned = set()


def z(*args, status=0):
    r = subprocess.run([binary, *args], capture_output=True, timeout=12, text=True)
    assert r.returncode == status, (args, r.returncode, r.stderr[-400:])
    return r.stdout.strip()


def inspect(cid):
    return json.loads(z("inspect", cid))


def wait(cid, check):
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        data = inspect(cid)
        if check(data):
            return data
        time.sleep(.025)
    raise AssertionError(data)


def start(*args):
    cid = z("run", "-d", *common, *args)
    owned.add(cid)
    return cid


def remove(cid):
    z("rm", "-f", cid)
    owned.remove(cid)


def exercise(root):
    fs = root / "fs.tar"
    with tarfile.open(fs, "w") as tar:
        data = Path(shutil.which("busybox")).read_bytes()
        f = tarfile.TarInfo("bin/busybox")
        f.size, f.mode = len(data), 0o755
        tar.addfile(f, io.BytesIO(data))
        f = tarfile.TarInfo("bin/sh")
        f.type, f.linkname = tarfile.SYMTYPE, "busybox"
        tar.addfile(f)
    z("import", fs, "ops")
    info = json.loads(z("system", "info", "--json"))
    assert info["uid"] == os.getuid()
    assert json.loads(z("version", "--json"))["os"] == "linux"
    assert json.loads(z("system", "df", "--json"))["cache"]["allocated_bytes"] > 0
    for args in (("--restart=bad",), ("--restart=always", "--rm"),
                 ("--health-timeout", "1s"), ("--health-retries=0",),
                 ("--health-cmd", "true", "--no-healthcheck"),
                 ("--cpuset-cpus=3-1",), ("--cpuset-mems=,",)):
        z("run", *common, *args, "ops", bb, "true", status=125)
    core = str(min(os.sched_getaffinity(0)))
    cg_rel = Path("/proc/self/cgroup").read_text().strip().split("::", 1)[-1]
    cg_parent = Path("/sys/fs/cgroup" + cg_rel).parent
    has_cpuset = info["cgroup_delegated"] and "cpuset" in (cg_parent / "cgroup.controllers").read_text().split()
    if has_cpuset:
        node = (cg_parent / "cpuset.mems.effective").read_text().strip().split(",")[0].split("-")[0]
        cid = start(f"--cpuset-cpus={core},{core}", f"--cpuset-mems={node}", "ops", bb, "sleep", "30")
        pid = inspect(cid)["pid"]
        leaf = Path("/sys/fs/cgroup" + Path(f"/proc/{pid}/cgroup").read_text().strip().split("::", 1)[1])
        assert (leaf / "cpuset.cpus").read_text().strip() == core
        assert (leaf / "cpuset.mems").read_text().strip() == node
        remove(cid)
    else:
        expected = "CpuSetControllerNotDelegated" if info["cgroup_delegated"] else "CgroupDelegationUnavailable"
        for flag in (f"--cpuset-cpus={core}", "--cpuset-mems=0"):
            err = subprocess.run([binary, "run", "--rm", *common, flag, "ops", bb, "true"],
                                 capture_output=True, timeout=12, text=True)
            assert err.returncode == 125 and expected in err.stderr, (flag, err.returncode, err.stderr)

    cid = start("--health-cmd", "test -e /ready", "--health-interval=100ms",
                "--health-retries=2", "--health-start-period=350ms", "--health-start-interval=100ms",
                "-e", "TOKEN=synthetic-hidden", "ops", bb, "sleep", "120")
    assert inspect(cid)["health"]["status"] == "starting"
    wait(cid, lambda data: data["health"]["status"] == "unhealthy")
    z("exec", cid, bb, "touch", "/ready")
    wait(cid, lambda data: data["health"]["status"] == "healthy")
    z("stop", "-t", "0", cid)
    assert inspect(cid)["health"]["failing_streak"] == 0
    remove(cid)
    events = z("events", "--json", "--since=60s", "--container", cid)
    assert "synthetic-hidden" not in events and "/ready" not in events
    actions = [json.loads(line)["action"] for line in events.splitlines()]
    assert actions == ["create", "start", "unhealthy", "healthy", "stopped", "remove"], actions

    cid = start("--health-cmd", "/bin/busybox sleep 60; true", "--health-timeout=120ms",
                "--health-retries=1", "ops", bb, "sleep", "120")
    result = json.loads(z("healthcheck", "run", cid, status=1))
    assert result["timed_out"] and result["exit_code"] == 124
    tasks = z("exec", cid, bb, "ps", "-o", "pid,ppid,stat,comm")
    assert len(tasks.splitlines()) == 3, tasks
    remove(cid)

    cid = start("--restart=on-failure:2", "ops", bb, "sh", "-ec", "echo + >>/count; echo try; exit 7")
    assert z("wait", cid) == "7"
    assert inspect(cid)["restart_count"] == 2
    assert z("logs", cid).splitlines() == ["try"] * 3
    z("cp", cid + ":/count", root / "count")
    assert (root / "count").read_bytes() == b"+\n" * 3
    log = [json.loads(line) for line in z("events", "--container", cid, "--json").splitlines()]
    gaps = [b["time_ns"] - a["time_ns"] for a, b in zip(log, log[1:]) if b["action"] == "restart"]
    assert len(gaps) == 2 and gaps[0] >= 95_000_000 and gaps[1] >= 195_000_000, gaps
    remove(cid)
    cid = start("--restart=always", "ops", bb, "true")
    wait(cid, lambda data: data["state"] == "restarting" and data["restart_count"] >= 1)
    z("stop", cid)
    assert inspect(cid)["state"] == "stopped"
    remove(cid)
    cid = start("--restart=on-failure", "ops", bb, "true")
    assert z("wait", cid) == "0" and inspect(cid)["restart_count"] == 0
    remove(cid)

    cid = z("create", *common, "--stop-timeout=0", "--restart=unless-stopped", "ops", bb, "sleep", "60")
    owned.add(cid)
    service = z("generate", "systemd", cid)
    assert "WantedBy=default.target" in service and "KillMode=mixed" in service
    commands = {line.split("=", 1)[0]: shlex.split(line.split("=", 1)[1])
                for line in service.splitlines() if line.startswith("Exec")}
    assert all(cmd[0] == binary and cmd[-1] == cid for cmd in commands.values())
    for stage in ("shutdown", "manual"):
        with subprocess.Popen(commands["ExecStart"]) as process:
            wait(cid, lambda data: data["state"] == "running")
            if stage == "shutdown":
                subprocess.run(commands["ExecStop"], timeout=10, check=True)
                assert inspect(cid)["reason"] == "unit-shutdown"
            else:
                z("stop", cid)
            process.wait(timeout=8)
    subprocess.run(commands["ExecStart"], timeout=5, check=True)
    assert inspect(cid)["state"] == "stopped"
    z("system", "prune", "--dry-run")
    z("system", "prune")
    assert inspect(cid)["state"] == "stopped"
    remove(cid)
    assert not list((root / "run/zctr/containers").iterdir())
    history = root / "data/zctr/events.jsonl"
    assert history.stat().st_mode & 0o777 == 0o600
    with history.open("ab") as out:
        out.truncate(1024 * 1024)
    cid = start("ops", bb, "true")
    z("wait", cid)
    remove(cid)
    assert (history.parent / "events.1.jsonl").stat().st_size == 1024 * 1024
    assert history.stat().st_size < 8192


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        os.environ["XDG_" + key] = str(root / sub)
    try:
        exercise(root)
    finally:
        for cid in list(owned):
            remove(cid)
print("Health, timeout cleanup, retry backoff, events, user units and system reports passed")
