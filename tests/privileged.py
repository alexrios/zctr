"""Verify strictly rootless --privileged profile, nested cgroups, sysctls, and isolation."""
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
bb = "/bin/busybox"


def z(env, *args, status=0):
    p = subprocess.run([binary, *args], env=env, capture_output=True, text=True, timeout=30)
    assert p.returncode == status, (args, p.returncode, p.stdout[-400:], p.stderr[-400:])
    return p.stdout.strip(), p.stderr.strip()


def make_env(root):
    env = os.environ.copy()
    env["HOME"] = str(root / "home")
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        env["XDG_" + key] = str(root / sub)
    (root / "home").mkdir(parents=True, exist_ok=True)
    env.pop("ZCTR_CONFIG", None)
    return env


def build_base(env, root):
    fs = root / "base.tar"
    data = Path(shutil.which("busybox")).read_bytes()
    with tarfile.open(fs, "w") as tar:
        for d in ("bin", "tmp", "proc", "sys", "dev"):
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            tar.addfile(ti)
        fi = tarfile.TarInfo("bin/busybox")
        fi.size = len(data)
        fi.mode = 0o755
        tar.addfile(fi, io.BytesIO(data))
        for applet in ("sh", "mount", "umount", "unshare", "cat", "mkdir", "touch", "awk", "grep", "test", "true", "echo", "sleep", "ls", "chmod"):
            li = tarfile.TarInfo(f"bin/{applet}")
            li.type = tarfile.SYMTYPE
            li.linkname = "busybox"
            tar.addfile(li)
    z(env, "import", str(fs), "privtest")


def exercise(root):
    env = make_env(root)
    build_base(env, root)
    info = json.loads(z(env, "system", "info", "--json")[0])
    cg_delegated = info["cgroup_delegated"]
    can_private = (
        not info["no_new_privileges"]
        and Path("/usr/bin/newuidmap").exists()
        and Path("/usr/bin/newgidmap").exists()
    )

    # 1. Validation checks
    z(env, "run", "--rm", "--network=none", "--privileged", "--userns=single",
      "--pull=never", "privtest", bb, "true", status=125)
    z(env, "run", "--rm", "--network=none", "--sysctl", "kernel.core_pattern=/tmp/x",
      "--pull=never", "privtest", bb, "true", status=125)
    z(env, "run", "--rm", "--network=none", "--init=true",
      "--pull=never", "privtest", bb, "true", status=125)
    z(env, "run", "--rm", "--network=none", "--init=false", "--userns=single",
      "--pull=never", "privtest", bb, "true")

    # 2. Default container retains strict isolation
    out_def, _ = z(env, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
                   "privtest", bb, "sh", "-ec", """
nnp=$(awk '/^NoNewPrivs:/{print $2}' /proc/self/status)
cap=$(awk '/^CapEff:/{print $2}' /proc/self/status)
mkdir -p /tmp/mnt
if mount -t tmpfs tmpfs /tmp/mnt 2>/dev/null; then echo MOUNT_ALLOWED; else echo MOUNT_BLOCKED; fi
if unshare -m true 2>/dev/null; then echo UNSHARE_ALLOWED; else echo UNSHARE_BLOCKED; fi
if echo 0 > /proc/sys/net/ipv4/ip_unprivileged_port_start 2>/dev/null; then echo PROCSYS_RW; else echo PROCSYS_RO; fi
echo "nnp=$nnp cap=$cap"
""")
    assert "MOUNT_BLOCKED" in out_def, out_def
    assert "UNSHARE_BLOCKED" in out_def, out_def
    assert "PROCSYS_RO" in out_def, out_def
    assert "nnp=1 cap=0000000000000000" in out_def, out_def

    if not can_private:
        print("Privileged userns=private checks skipped (NoNewPrivs active or map helpers absent)", flush=True)
        print("Privileged rootless profile validation and default isolation passed")
        return

    # 3. --privileged rootless system container
    cid = ""
    try:
        cid, _ = z(env, "run", "-d", "--name", "priv-box", "--privileged",
                   "--cgroupns=private", "--init=false",
                   "--security-opt", "seccomp=unconfined",
                   "--security-opt", "apparmor=unconfined",
                   "--sysctl", "net.ipv4.ip_unprivileged_port_start=0",
                   "--network=none", "--pull=never", "--stop-timeout=0",
                   "privtest", bb, "sh", "-ec", """
mkdir -p /tmp/mnt /sys/fs/cgroup/init /sys/fs/cgroup/nested/leaf 2>/dev/null || true
mount -t tmpfs tmpfs /tmp/mnt
echo ok > /tmp/mnt/flag
mount --make-rshared /
unshare -m -p -f /bin/busybox true
if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
  echo $$ > /sys/fs/cgroup/init/cgroup.procs
fi
exec /bin/busybox sleep 120
""")
        # Wait until workload is ready
        ready = False
        import time
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            p = subprocess.run([binary, "exec", "--privileged", cid, bb, "test", "-f", "/tmp/mnt/flag"],
                               env=env, capture_output=True, timeout=5)
            if p.returncode == 0:
                ready = True
                break
            time.sleep(0.1)
        assert ready, z(env, "logs", cid)[0]

        exec_out, _ = z(env, "exec", "--privileged", cid, bb, "sh", "-ec", """
echo "nnp=$(awk '/^NoNewPrivs:/{print $2}' /proc/self/status)"
echo "port_start=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"
echo "cap=$(awk '/^CapEff:/{print $2}' /proc/self/status)"
echo "fuse=$(test -e /dev/fuse && echo yes || echo no)"
echo "tun=$(test -e /dev/net/tun && echo yes || echo no)"
echo "cgv2=$(test -f /sys/fs/cgroup/cgroup.controllers && echo yes || echo no)"
echo "uid_map=$(awk '{print $1,$2,$3}' /proc/self/uid_map | head -n1)"
echo "uid_range=$(awk 'NR==2{print $3}' /proc/self/uid_map)"
""")
        assert "nnp=0" in exec_out, exec_out
        assert "port_start=0" in exec_out, exec_out
        assert "cap=0000000000000000" not in exec_out, exec_out
        assert "cgv2=yes" in exec_out, exec_out
        assert "uid_range=" in exec_out and "uid_range=\n" not in exec_out + "\n", exec_out

        if Path("/dev/fuse").exists():
            assert "fuse=yes" in exec_out, exec_out
        if Path("/dev/net/tun").exists():
            assert "tun=yes" in exec_out, exec_out

        if cg_delegated:
            stats = json.loads(z(env, "stats", "--json", cid)[0])
            assert stats["id"] == cid and stats["pids"] >= 1, stats
            top = json.loads(z(env, "top", "--json", cid)[0])
            assert any(p["pid"] > 0 for p in top), top
            cg_path = Path(stats["cgroup"])
            assert (cg_path / "payload/init/cgroup.procs").exists(), list(cg_path.rglob("*"))
        else:
            cg_path = None

        z(env, "rm", "-f", cid)
        removed_id = cid
        cid = ""
        assert z(env, "ps", "-aq")[0] == ""
        if cg_path is not None:
            assert not cg_path.exists(), f"cgroup left behind: {cg_path}"
            assert not (cg_path.parent / f"zctr-{removed_id}").exists()
    finally:
        if cid:
            subprocess.run([binary, "rm", "-f", cid], env=env, capture_output=True, timeout=15)

    # 4. Detached PTY keeps /dev/console alive even if PID 1 closes inherited stdio.
    tty_cid = ""
    try:
        tty_cid, _ = z(env, "run", "-d", "-t", "--name", "priv-tty", "--privileged",
                       "--network=none", "--pull=never", "--stop-timeout=0",
                       "privtest", bb, "sh", "-ec",
                       "exec 0<&- 1>&- 2>&-; /bin/busybox sleep 0.2; echo console-reopen-ok > /dev/console")
        code, _ = z(env, "wait", tty_cid)
        assert code == "0", code
        tty_logs, _ = z(env, "logs", tty_cid)
        assert "console-reopen-ok" in tty_logs, repr(tty_logs)
        z(env, "rm", "-f", tty_cid)
        tty_cid = ""
    finally:
        if tty_cid:
            subprocess.run([binary, "rm", "-f", tty_cid], env=env, capture_output=True, timeout=15)

    # Verify no residual mounts under temp root
    mountinfo = Path("/proc/self/mountinfo").read_text()
    assert str(root) not in mountinfo, f"residual mount under {root}"
    print("Privileged rootless profile, nested cgroups, sysctls and default isolation passed")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
