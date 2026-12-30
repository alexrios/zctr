"""End-to-end rootless DinD tests: zctr-in-zctr, docker:27-dind TCP 2375 and mTLS 2376."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

binary = str(Path(sys.argv[1]).resolve())
host_docker = shutil.which("docker")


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


def run_host_docker(env, *args, status=0, timeout=180, input_file=None):
    p = subprocess.run(
        [host_docker, *args],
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


def is_passt_20240220():
    pasta_bin = shutil.which("pasta")
    if not pasta_bin:
        return False
    try:
        v = subprocess.run([pasta_bin, "--version"], capture_output=True, text=True, timeout=5)
        text = (v.stdout + "\n" + v.stderr).strip()
        if "unknown version" not in text.lower() and v.returncode == 0:
            return "20240220" in text or "2024_02_20" in text
    except (FileNotFoundError, subprocess.TimeoutExpired):
        return False
    if Path(pasta_bin).resolve() != Path("/usr/bin/pasta"):
        return False
    try:
        p = subprocess.run(
            ["dpkg-query", "-W", "-f=${Version}", "passt"],
            capture_output=True, text=True, timeout=5,
        )
        return p.returncode == 0 and p.stdout.strip().startswith("0.0~git20240220")
    except (FileNotFoundError, subprocess.TimeoutExpired):
        return False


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

    # Case B: docker:27-dind over plaintext TCP 2375 + external pull + nested outbound HTTPS.
    print("[dind] Case B: docker:27-dind (TCP 2375 + pull + outbound HTTPS)", flush=True)
    run(env, "pull", "docker:27-dind", timeout=300)
    cid = ""
    try:
        cid, _ = run(
            env, "docker", "run", "-d", "--privileged", "--name", "dind",
            "-e", "DOCKER_TLS_CERTDIR=",
            "-p", "127.0.0.1::2375",
            "--stop-timeout=5",
            "docker:27-dind",
            timeout=120,
        )
        addr = run(env, "port", "dind", "2375/tcp")[0].splitlines()[0].strip()
        assert addr.startswith("127.0.0.1:") and int(addr.rsplit(":", 1)[1]) > 0, addr
        tcp_url = f"tcp://{addr}"
        d_env = env.copy()
        d_env["DOCKER_HOST"] = tcp_url
        d_env.pop("DOCKER_TLS_VERIFY", None)
        d_env.pop("DOCKER_CERT_PATH", None)

        deadline = time.monotonic() + 90
        ready = False
        last_err = ""
        while time.monotonic() < deadline:
            if host_docker:
                p = subprocess.run(
                    [host_docker, "info"],
                    env=d_env, capture_output=True, text=True, timeout=15,
                )
                if p.returncode == 0:
                    ready = True
                    break
                last_err = p.stderr.strip() or p.stdout.strip()
            else:
                try:
                    with urllib.request.urlopen(f"http://{addr}/_ping", timeout=3) as resp:
                        if resp.read().strip() == b"OK":
                            ready = True
                            break
                except Exception as exc:
                    last_err = str(exc)
            time.sleep(0.5)
        if not ready:
            logs = subprocess.run([binary, "logs", "dind"], env=env, capture_output=True, text=True, timeout=15)
            raise AssertionError(
                f"dockerd TCP 2375 not ready ({tcp_url}): last_err={last_err!r}\n"
                f"logs={logs.stdout[-1500:]}\n{logs.stderr[-1500:]}"
            )

        if is_passt_20240220():
            # Upstream passt 0.0~git20240220 emits a bogus TCP flags=0x00 frame after PSH+ACK,
            # causing nf_conntrack to miss reverse-DNAT and reset forwarded docker0->pasta flows.
            run(
                env, "docker", "exec", "dind",
                "iptables", "-t", "raw", "-A", "PREROUTING",
                "-p", "tcp", "--tcp-flags", "ALL", "NONE", "-j", "DROP",
            )
            print("[dind] Note: applied raw PREROUTING drop for upstream passt 0.0~git20240220 flags=0x00 bug", flush=True)

        if host_docker:
            run_host_docker(d_env, "pull", "alpine:3.21", timeout=180)
            out_b, _ = run_host_docker(d_env, "run", "--rm", "alpine:3.21", "uname", "-s", timeout=60)
            assert out_b == "Linux", out_b
            html, _ = run_host_docker(
                d_env, "run", "--rm", "alpine:3.21",
                "wget", "-qO-", "--timeout=15", "https://example.com",
                timeout=60,
            )
            assert "Example Domain" in html, html[:300]
            with alpine_tar.open("rb") as fh:
                run_host_docker(d_env, "load", timeout=120, input_file=fh)
            out_load, _ = run_host_docker(d_env, "run", "--rm", "alpine:latest", "uname", "-s", timeout=60)
            assert out_load == "Linux", out_load
            print(f"[dind] Case B passed ({tcp_url}): pull alpine:3.21 + HTTPS + load + run -> {out_b}", flush=True)
        else:
            run(env, "docker", "exec", "dind", "docker", "-H", "tcp://127.0.0.1:2375", "pull", "alpine:3.21", timeout=180)
            out_b, _ = run(env, "docker", "exec", "dind", "docker", "-H", "tcp://127.0.0.1:2375", "run", "--rm", "alpine:3.21", "uname", "-s", timeout=60)
            assert out_b == "Linux", out_b
            html, _ = run(
                env, "docker", "exec", "dind", "docker", "-H", "tcp://127.0.0.1:2375",
                "run", "--rm", "alpine:3.21", "wget", "-qO-", "--timeout=15", "https://example.com",
                timeout=60,
            )
            assert "Example Domain" in html, html[:300]
            with alpine_tar.open("rb") as fh:
                run(env, "docker", "exec", "-i", "dind", "docker", "load", timeout=120, input_file=fh)
            out_load, _ = run(env, "docker", "exec", "dind", "docker", "run", "--rm", "alpine:latest", "uname", "-s", timeout=60)
            assert out_load == "Linux", out_load
            print(f"[dind] Case B passed ({tcp_url} fallback): pull alpine:3.21 + HTTPS + load + run -> {out_b}", flush=True)
    finally:
        if cid:
            subprocess.run([binary, "docker", "rm", "-fv", "dind"], env=env, capture_output=True, timeout=30)

    # Case C: docker:27-dind over mTLS TCP 2376 + unauthenticated rejection + external pull.
    if host_docker:
        print("[dind] Case C: docker:27-dind (mTLS TCP 2376 + pull)", flush=True)
        certs_dir = root / "certs"
        certs_dir.mkdir(mode=0o755)
        tls_cid = ""
        try:
            tls_cid, _ = run(
                env, "docker", "run", "-d", "--privileged", "--name", "dind-tls",
                "-e", "DOCKER_TLS_CERTDIR=/certs",
                "-v", f"{certs_dir}:/certs",
                "-p", "127.0.0.1::2376",
                "--stop-timeout=5",
                "docker:27-dind",
                timeout=120,
            )
            tls_addr = run(env, "port", "dind-tls", "2376/tcp")[0].splitlines()[0].strip()
            assert tls_addr.startswith("127.0.0.1:") and int(tls_addr.rsplit(":", 1)[1]) > 0, tls_addr
            tls_url = f"tcp://{tls_addr}"
            client_dir = certs_dir / "client"
            tls_env = env.copy()
            tls_env["DOCKER_HOST"] = tls_url
            tls_env["DOCKER_TLS_VERIFY"] = "1"
            tls_env["DOCKER_CERT_PATH"] = str(client_dir)

            deadline = time.monotonic() + 90
            ready = False
            last_err = ""
            while time.monotonic() < deadline:
                if all((client_dir / name).is_file() for name in ("ca.pem", "cert.pem", "key.pem")):
                    p = subprocess.run(
                        [host_docker, "info"],
                        env=tls_env, capture_output=True, text=True, timeout=15,
                    )
                    if p.returncode == 0:
                        ready = True
                        break
                    last_err = p.stderr.strip() or p.stdout.strip()
                time.sleep(0.5)
            if not ready:
                logs = subprocess.run([binary, "logs", "dind-tls"], env=env, capture_output=True, text=True, timeout=15)
                raise AssertionError(
                    f"dockerd mTLS 2376 not ready ({tls_url}): last_err={last_err!r}\n"
                    f"logs={logs.stdout[-1500:]}\n{logs.stderr[-1500:]}"
                )

            no_tls_env = env.copy()
            no_tls_env["DOCKER_HOST"] = tls_url
            no_tls_env.pop("DOCKER_TLS_VERIFY", None)
            no_tls_env.pop("DOCKER_CERT_PATH", None)
            unauth = subprocess.run(
                [host_docker, "info"],
                env=no_tls_env, capture_output=True, text=True, timeout=15,
            )
            assert unauth.returncode != 0, f"expected unauthenticated TCP 2376 to fail: {unauth.stdout}"

            run_host_docker(tls_env, "pull", "alpine:3.21", timeout=180)
            rel_c, _ = run_host_docker(
                tls_env, "run", "--rm", "alpine:3.21", "cat", "/etc/alpine-release",
                timeout=60,
            )
            assert rel_c.startswith("3.21."), rel_c
            print(f"[dind] Case C passed ({tls_url}): unauth rejected + mTLS pull/run -> alpine {rel_c}", flush=True)
        finally:
            if tls_cid:
                subprocess.run([binary, "docker", "rm", "-fv", "dind-tls"], env=env, capture_output=True, timeout=30)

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
    cases = (
        "zctr-in-zctr + docker:27-dind TCP 2375 + mTLS 2376"
        if host_docker
        else "zctr-in-zctr + docker:27-dind TCP 2375; mTLS 2376 skipped (no host docker CLI)"
    )
    print(f"DinD tests ({cases}) passed with 0 orphans")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
