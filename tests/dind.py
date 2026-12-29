"""End-to-end rootless DinD tests: zctr-in-zctr and docker:27-dind."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())


def run(env, *args, status=0, timeout=180, input_file=None):
    p = subprocess.run(
        [binary, *args],
        env=env,
        stdin=input_file,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    assert p.returncode == status, (args, p.returncode, p.stdout[-600:], p.stderr[-600:])
    return p.stdout.strip(), p.stderr.strip()


def snapshot_pids():
    out = subprocess.check_output(["ps", "-eo", "pid,comm"], text=True)
    pids = set()
    for line in out.splitlines()[1:]:
        parts = line.split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            comm = parts[1].strip()
            if comm in ("zctr-watch", "pasta", "crun", "dockerd", "containerd"):
                pids.add((int(parts[0]), comm))
    return pids


def snapshot_cgroups():
    cg_root = Path("/sys/fs/cgroup")
    rel = ""
    for line in Path("/proc/self/cgroup").read_text().splitlines():
        if line.startswith("0::"):
            rel = line[3:].lstrip("/")
            break
    base = cg_root / rel if rel else cg_root
    if not base.exists():
        return set()
    hits = set()
    for p in base.rglob("zctr-*"):
        if p.is_dir():
            hits.add(str(p))
    return hits


def make_env(root):
    env = os.environ.copy()
    env["HOME"] = str(root / "home")
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        env["XDG_" + key] = str(root / sub)
    (root / "home").mkdir(parents=True, exist_ok=True)
    env.pop("ZCTR_CONFIG", None)
    return env


def exercise(root):
    before = snapshot_pids()
    cgroups_before = snapshot_cgroups()
    env = make_env(root)
    work = root / "work"
    work.mkdir(mode=0o755)
    alpine_tar = work / "alpine.tar"

    # Pull alpine once and save as Docker archive for both inner engines.
    run(env, "pull", "alpine:latest", timeout=180)
    run(env, "save", "--format=docker", "-o", str(alpine_tar), "alpine:latest", timeout=120)
    alpine_tar.chmod(0o644)

    # Case A: zctr-in-zctr (unprivileged nested user running static zctr).
    print("[dind] Case A: zctr-in-zctr", flush=True)
    inner_script = r"""
set -eu
adduser -D -u 1000 runner 2>/dev/null || true
if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
  mkdir -p /sys/fs/cgroup/inner/shell
  chown -R runner:runner /sys/fs/cgroup/inner
fi
su - runner -s /bin/sh -c '
set -eu
if [ -d /sys/fs/cgroup/inner/shell ] && [ -w /sys/fs/cgroup/inner/shell/cgroup.procs ]; then
  echo $$ > /sys/fs/cgroup/inner/shell/cgroup.procs || true
fi
export HOME=/home/runner
export XDG_DATA_HOME=/home/runner/.local/share
export XDG_CONFIG_HOME=/home/runner/.config
export XDG_CACHE_HOME=/home/runner/.cache
export XDG_RUNTIME_DIR=/tmp/runner-runtime
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
zctr load -i /work/alpine.tar --name alpine:latest
out=$(zctr run --rm --network=none --userns=single alpine:latest uname -s)
test "$out" = "Linux"
rel=$(zctr run --rm --network=none --userns=single alpine:latest cat /etc/alpine-release)
test -n "$rel"
test -z "$(zctr ps -aq)"
echo "INNER_ZCTR_OK:$out:$rel"
'
"""
    out_a, err_a = run(
        env, "run", "--rm", "--privileged", "--network=none",
        "-v", f"{binary}:/usr/local/bin/zctr:ro",
        "-v", f"{work}:/work:ro",
        "alpine:latest", "sh", "-ec", inner_script,
        timeout=180,
    )
    assert "INNER_ZCTR_OK:Linux:" in out_a, (out_a, err_a)
    print(f"[dind] Case A passed: {out_a}", flush=True)

    # Case B: docker:27-dind (real inner dockerd).
    print("[dind] Case B: docker:27-dind", flush=True)
    run(env, "pull", "docker:27-dind", timeout=300)
    cid = ""
    try:
        cid, _ = run(
            env, "docker", "run", "-d", "--privileged", "--name", "dind",
            "-e", "DOCKER_TLS_CERTDIR=",
            "--stop-timeout=5",
            "docker:27-dind",
            timeout=120,
        )
        deadline = time.monotonic() + 90
        ready = False
        last_err = ""
        while time.monotonic() < deadline:
            p = subprocess.run(
                [binary, "docker", "exec", "dind", "docker", "info"],
                env=env, capture_output=True, text=True, timeout=15,
            )
            if p.returncode == 0:
                ready = True
                break
            last_err = p.stderr.strip() or p.stdout.strip()
            time.sleep(0.5)
        if not ready:
            logs = subprocess.run([binary, "logs", "dind"], env=env, capture_output=True, text=True, timeout=15)
            raise AssertionError(f"dockerd not ready: last_err={last_err!r}\nlogs={logs.stdout[-1500:]}\n{logs.stderr[-1500:]}")

        with alpine_tar.open("rb") as fh:
            run(env, "docker", "exec", "-i", "dind", "docker", "load", timeout=120, input_file=fh)
        out_b, _ = run(env, "docker", "exec", "dind", "docker", "run", "--rm", "alpine:latest", "uname", "-s", timeout=60)
        assert out_b == "Linux", out_b
        print(f"[dind] Case B passed: docker run alpine -> {out_b}", flush=True)
    finally:
        if cid:
            subprocess.run([binary, "docker", "rm", "-fv", "dind"], env=env, capture_output=True, timeout=30)

    # Zero-orphan verification.
    assert run(env, "ps", "-aq")[0] == ""
    assert run(env, "volume", "ls", "-q")[0] == ""
    mountinfo = Path("/proc/self/mountinfo").read_text()
    assert str(root) not in mountinfo, f"residual mount under {root}"
    new_cgroups = snapshot_cgroups() - cgroups_before
    assert not new_cgroups, f"residual cgroup dirs: {sorted(new_cgroups)}"
    time.sleep(0.3)
    leaked = snapshot_pids() - before
    assert not leaked, f"leaked processes: {leaked}"
    print("DinD tests (zctr-in-zctr + docker:27-dind) passed with 0 orphans")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
