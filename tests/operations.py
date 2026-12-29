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
                 ("--cpuset-cpus=3-1",), ("--cpuset-mems=,",),
                 ("--cpuset-cpus=+0",), ("--cpuset-mems=1_2",)):
        z("run", *common, *args, "ops", bb, "true", status=125)
    core = str(min(os.sched_getaffinity(0)))
    cg_rel = Path("/proc/self/cgroup").read_text().strip().split("::", 1)[-1]
    cg_parent = Path("/sys/fs/cgroup" + cg_rel).parent
    if info["cgroup_delegated"]:
        ctrls = set((cg_parent / "cgroup.subtree_control").read_text().split())
        lim_args = []
        if "memory" in ctrls:
            lim_args.extend(["--memory=32m"])
        if "cpu" in ctrls:
            lim_args.extend(["--cpus=0.5"])
        if "pids" in ctrls:
            lim_args.extend(["--pids-limit=64"])
        if lim_args:
            lcid = start(*lim_args, "ops", bb, "sleep", "30")
            lpid = inspect(lcid)["pid"]
            lleaf = Path("/sys/fs/cgroup" + Path(f"/proc/{lpid}/cgroup").read_text().strip().split("::", 1)[1])
            if "memory" in ctrls:
                assert (lleaf / "memory.max").read_text().strip() == str(32 * 1024 * 1024)
            if "cpu" in ctrls:
                assert (lleaf / "cpu.max").read_text().strip() == "50000 100000"
            if "pids" in ctrls:
                assert (lleaf / "pids.max").read_text().strip() == "64"
            remove(lcid)
    has_cpuset = info["cgroup_delegated"] and "cpuset" in (cg_parent / "cgroup.subtree_control").read_text().split()
    if has_cpuset:
        node = (cg_parent / "cpuset.mems.effective").read_text().strip().split(",")[0].split("-")[0]
        cid = start(f"--cpuset-cpus={core},{core}", f"--cpuset-mems={node}", "ops", bb, "sleep", "30")
        pid = inspect(cid)["pid"]
        leaf = Path("/sys/fs/cgroup" + Path(f"/proc/{pid}/cgroup").read_text().strip().split("::", 1)[1])
        assert (leaf / "cpuset.cpus").read_text().strip() == core
        assert (leaf / "cpuset.cpus.effective").read_text().strip() == core
        assert (leaf / "cpuset.mems").read_text().strip() == node
        assert (leaf / "cpuset.mems.effective").read_text().strip() == node
        assert os.sched_getaffinity(pid) == {int(core)}
        remove(cid)
        for bad_flag in ("--cpuset-cpus=4095", "--cpuset-mems=4095"):
            err = subprocess.run([binary, "run", "--rm", *common, bad_flag, "ops", bb, "true"],
                                 capture_output=True, timeout=12, text=True)
            assert err.returncode == 125 and "InvalidCgroupValue" in err.stderr, (bad_flag, err.returncode, err.stderr)
        parent_cores = []
        for part in (cg_parent / "cpuset.cpus.effective").read_text().strip().split(","):
            if "-" in part:
                lo, hi = (int(x) for x in part.split("-", 1))
                parent_cores.extend(range(lo, hi + 1))
            elif part:
                parent_cores.append(int(part))
        if len(parent_cores) >= 2:
            allowed_core, excluded_core = str(parent_cores[0]), str(parent_cores[1])
            restricted = cg_parent / f"zctr-ops-{os.getpid()}"
            runner = restricted / "runner"
            try:
                restricted.mkdir(mode=0o700)
                (restricted / "cpuset.cpus").write_text(allowed_core)
                (restricted / "cpuset.mems").write_text(node)
                (restricted / "cgroup.subtree_control").write_text("+cpuset")
                runner.mkdir(mode=0o700)
                eff_err = subprocess.run(
                    ["sh", "-ec", f'echo $$ > "{runner}/cgroup.procs"; exec "$@"', "sh",
                     binary, "run", "--rm", *common, f"--cpuset-cpus={excluded_core}", "ops", bb, "true"],
                    capture_output=True, timeout=12, text=True,
                )
                assert eff_err.returncode == 125 and "CpuSetNotEffective" in eff_err.stderr, (eff_err.returncode, eff_err.stderr)
            finally:
                if runner.exists():
                    runner.rmdir()
                if restricted.exists():
                    restricted.rmdir()
        undelegated = cg_parent / f"zctr-nocpu-{os.getpid()}"
        no_runner = undelegated / "runner"
        try:
            undelegated.mkdir(mode=0o700)
            no_runner.mkdir(mode=0o700)
            missing = subprocess.run(
                ["sh", "-ec", f'echo $$ > "{no_runner}/cgroup.procs"; exec "$@"', "sh",
                 binary, "run", "--rm", *common, f"--cpuset-cpus={core}", "ops", bb, "true"],
                capture_output=True, timeout=12, text=True,
            )
            assert missing.returncode == 125 and "CpuSetControllerNotDelegated" in missing.stderr, (missing.returncode, missing.stderr)
        finally:
            if no_runner.exists():
                no_runner.rmdir()
            if undelegated.exists():
                undelegated.rmdir()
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

    for action in (("stop", "-t", "0"), ("kill",)):
        for attempt in range(6):
            probe_cmd = "/bin/busybox sleep 0.04" if attempt >= 4 else "true"
            rcid = start("--health-cmd", probe_cmd, "--health-interval=10ms",
                         "--health-retries=1", "ops", bb, "sleep", "120")
            wait(rcid, lambda data: data["health"]["status"] == "healthy")
            time.sleep(0.018 if attempt >= 4 else 0.006 + (attempt % 5) * 0.002)
            z(*action, rcid)
            z("wait", rcid)
            health_after = inspect(rcid)["health"]
            assert health_after["status"] == "healthy" and health_after["failing_streak"] == 0, (action, attempt, health_after)
            remove(rcid)

    zig_bin = shutil.which("zig")
    if zig_bin:
        mt_src = root / "mt_init.c"
        mt_src.write_text(
            "#define _GNU_SOURCE\n#include <pthread.h>\n#include <sys/syscall.h>\n#include <unistd.h>\n"
            "static void *worker(void *a){(void)a;for(;;)pause();return 0;}\n"
            "int main(void){pthread_t t;pthread_create(&t,0,worker,0);pthread_detach(t);"
            "usleep(120000);syscall(SYS_exit,0);}\n"
        )
        mt_bin = root / "mt_init"
        arch = "aarch64" if os.uname().machine in ("aarch64", "arm64") else "x86_64"
        subprocess.run([zig_bin, "cc", "-target", f"{arch}-linux-musl", "-O2", "-static",
                        str(mt_src), "-o", str(mt_bin)], check=True, capture_output=True)
        mt_tar = root / "mt.tar"
        with tarfile.open(mt_tar, "w") as tar:
            for rel_name, host_p in (("bin/busybox", Path(shutil.which("busybox"))), ("bin/mt_init", mt_bin)):
                blob = host_p.read_bytes()
                ti = tarfile.TarInfo(rel_name)
                ti.size, ti.mode = len(blob), 0o755
                tar.addfile(ti, io.BytesIO(blob))
            sh_link = tarfile.TarInfo("bin/sh")
            sh_link.type, sh_link.linkname = tarfile.SYMTYPE, "busybox"
            tar.addfile(sh_link)
        z("import", mt_tar, "mt-ops")
        for end_action in (("kill",), ("stop", "-t", "0")):
            mcid = start("--health-cmd", "/bin/busybox true", "--health-interval=15ms",
                         "--health-retries=1", "mt-ops", "/bin/mt_init")
            wait(mcid, lambda data: data["health"]["status"] == "healthy")
            mpid = inspect(mcid)["pid"]
            deadline = time.monotonic() + 4
            while time.monotonic() < deadline:
                stat_txt = Path(f"/proc/{mpid}/stat").read_text()
                if stat_txt[stat_txt.rfind(") ") + 2] == "Z":
                    break
                time.sleep(0.015)
            else:
                raise AssertionError("leader thread never entered Z state")
            time.sleep(0.06)
            assert inspect(mcid)["health"]["status"] == "healthy"
            assert inspect(mcid)["health"]["failing_streak"] == 0
            z("exec", mcid, bb, "true", status=125)
            z(*end_action, mcid)
            z("wait", mcid)
            assert inspect(mcid)["health"]["failing_streak"] == 0
            remove(mcid)

    scid = start("--health-cmd", "test -e /ok", "--health-interval=60s", "--health-retries=2", "ops", bb, "sleep", "120")
    z("exec", scid, bb, "touch", "/ok")
    assert json.loads(z("healthcheck", "run", scid))["status"] == "healthy"
    z("exec", scid, bb, "rm", "/ok")
    dip = json.loads(z("healthcheck", "run", scid, status=1))
    assert dip["status"] == "healthy" and dip["failing_streak"] == 1, dip
    tripped = json.loads(z("healthcheck", "run", scid, status=1))
    assert tripped["status"] == "unhealthy" and tripped["failing_streak"] == 2, tripped
    z("exec", scid, bb, "touch", "/ok")
    recovered = json.loads(z("healthcheck", "run", scid))
    assert recovered["status"] == "healthy" and recovered["failing_streak"] == 0, recovered
    remove(scid)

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
    assert "WantedBy=default.target" in service and "KillMode=mixed" in service and "Delegate=yes" in service
    unit_path = root / f"zctr-{cid}.service"
    unit_path.write_text(service + "\n")
    if shutil.which("systemd-analyze"):
        verify = subprocess.run(["systemd-analyze", "--user", "verify", str(unit_path)],
                                env=host_env, capture_output=True, timeout=10, text=True)
        assert verify.returncode == 0, (verify.returncode, verify.stderr)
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
            assert process.wait(timeout=8) == 0
    subprocess.run(commands["ExecStart"], timeout=5, check=True)
    assert inspect(cid)["state"] == "stopped"
    exercise_user_manager(root)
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


host_env = os.environ.copy()


def exercise_user_manager(root):
    host_run = host_env.get("XDG_RUNTIME_DIR", "")
    if (not host_run or not (Path(host_run) / "systemd/private").exists()
            or not shutil.which("systemctl")
            or "NoNewPrivs:\t1" in Path("/proc/self/status").read_text()):
        return
    probe = subprocess.run(["systemctl", "--user", "show-environment"],
                           env=host_env, capture_output=True, timeout=5)
    if probe.returncode != 0:
        return
    ucid = z("create", *common, "--stop-timeout=0", "--restart=unless-stopped", "ops", bb, "sleep", "60")
    owned.add(ucid)
    service = z("generate", "systemd", ucid)
    unit_name = f"zctr-test-{ucid[:16]}.service"
    unit_file = root / unit_name
    env_lines = "\n".join(
        f'Environment="XDG_{k}={os.environ["XDG_" + k]}"'
        for k in ("RUNTIME_DIR", "DATA_HOME", "CACHE_HOME", "CONFIG_HOME")
    )
    path_line = f'Environment="PATH={os.environ.get("PATH", "/usr/bin:/bin")}"'
    injected = service.replace("[Service]\n", f"[Service]\n{env_lines}\n{path_line}\n", 1)
    unit_file.write_text(injected + "\n")

    def sctl(*args, check=True):
        res = subprocess.run(["systemctl", "--user", *args], env=host_env,
                             capture_output=True, timeout=15, text=True)
        if check and res.returncode != 0:
            raise AssertionError((args, res.returncode, res.stderr))
        return res.stdout.strip()

    control_link = Path(host_run) / "systemd/user" / unit_name
    wants_link = Path(host_run) / "systemd/user/default.target.wants" / unit_name
    try:
        sctl("--runtime", "enable", str(unit_file))
        assert control_link.is_symlink() and wants_link.is_symlink()
        sctl("daemon-reload")
        sctl("start", unit_name)
        first = wait(ucid, lambda data: data["state"] == "running")["pid"]
        assert sctl("is-active", unit_name) == "active"
        assert z("exec", ucid, bb, "echo", "managed") == "managed"

        sctl("restart", unit_name)
        second = wait(ucid, lambda data: data["state"] == "running" and data["pid"] != first)["pid"]
        assert second != first and sctl("is-active", unit_name) == "active"

        sctl("stop", unit_name)
        assert sctl("is-active", unit_name, check=False) == "inactive"
        assert sctl("show", "-p", "Result", "--value", unit_name) == "success"
        assert inspect(ucid)["reason"] == "unit-shutdown"

        sctl("start", unit_name)
        wait(ucid, lambda data: data["state"] == "running")
        z("stop", ucid)
        deadline = time.monotonic() + 6
        while sctl("is-active", unit_name, check=False) == "active":
            assert time.monotonic() < deadline
            time.sleep(.025)
        assert sctl("show", "-p", "Result", "--value", unit_name) == "success"
        assert inspect(ucid)["state"] == "stopped" and inspect(ucid)["reason"] == "stopped"
        sctl("start", unit_name)
        assert inspect(ucid)["state"] == "stopped"
    finally:
        sctl("stop", unit_name, check=False)
        sctl("--runtime", "disable", unit_name, check=False)
        for link in (wants_link, control_link):
            if link.is_symlink() or link.exists():
                link.unlink()
        sctl("reset-failed", unit_name, check=False)
        sctl("daemon-reload", check=False)
        remove(ucid)
    assert not control_link.exists() and not wants_link.exists()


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
