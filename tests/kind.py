"""End-to-end rootless Kind v0.33.0 Kubernetes cluster test using zctr docker shim."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
_mise_kind = Path("/home/alexrios/.local/share/mise/installs/kind/latest/kind")
kind_bin = str(_mise_kind) if _mise_kind.exists() else shutil.which("kind")
CLUSTER_NAME = "zctr-kind"
NODE_NAME = f"{CLUSTER_NAME}-control-plane"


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
    return {str(p) for p in base.rglob("zctr-*") if p.is_dir()}


def snapshot_pids():
    out = subprocess.check_output(["ps", "-eo", "pid,comm"], text=True)
    pids = set()
    for line in out.splitlines()[1:]:
        parts = line.split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            comm = parts[1].strip()
            if comm in ("zctr-watch", "pasta", "crun", "dockerd", "containerd", "kubelet"):
                pids.add((int(parts[0]), comm))
    return pids


def run(cmd, env, timeout=180, check=True):
    p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout)
    if check and p.returncode != 0:
        raise AssertionError(
            f"cmd={cmd!r} rc={p.returncode}\nstdout={p.stdout[-1500:]}\nstderr={p.stderr[-1500:]}"
        )
    return p


def exercise(root):
    before = snapshot_pids()
    cgroups_before = snapshot_cgroups()
    bin_dir = root / "bin"
    bin_dir.mkdir(mode=0o755)
    docker_shim = bin_dir / "docker"
    docker_shim.symlink_to(binary)

    env = os.environ.copy()
    env["HOME"] = str(root / "home")
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        env["XDG_" + key] = str(root / sub)
    (root / "home").mkdir(parents=True, exist_ok=True)
    env["KUBECONFIG"] = str(root / "kubeconfig")
    env["PATH"] = f"{bin_dir}:{env['PATH']}"
    env["KIND_EXPERIMENTAL_PROVIDER"] = "docker"
    env.pop("ZCTR_CONFIG", None)

    created = False
    try:
        print("[kind] Creating cluster...", flush=True)
        run([kind_bin, "create", "cluster", "--name", CLUSTER_NAME, "--wait", "180s", "-v", "2"],
            env, timeout=480)
        created = True

        kubectl = shutil.which("kubectl", path=env["PATH"])
        if not kubectl:
            kubectl_path = bin_dir / "kubectl"
            run([str(docker_shim), "cp", f"{NODE_NAME}:/usr/bin/kubectl", str(kubectl_path)], env, timeout=60)
            kubectl_path.chmod(0o755)
            kubectl = str(kubectl_path)

        print("[kind] Checking cluster-info and node Ready...", flush=True)
        run([kubectl, "cluster-info"], env, timeout=60)
        run([kubectl, "wait", "--for=condition=Ready", f"node/{NODE_NAME}", "--timeout=120s"], env, timeout=150)

        print("[kind] Building and loading local/echo:v1...", flush=True)
        ctx = root / "echo-ctx"
        ctx.mkdir()
        shutil.copyfile(shutil.which("busybox"), ctx / "busybox")
        (ctx / "index.html").write_text("zctr-kind-ok\n")
        (ctx / "Dockerfile").write_text(
            "FROM scratch\n"
            "COPY --chmod=755 busybox /bin/busybox\n"
            "COPY index.html /www/index.html\n"
            'CMD ["/bin/busybox", "httpd", "-f", "-p", "8080", "-h", "/www"]\n'
        )
        run([str(docker_shim), "build", "--network=none", "-t", "local/echo:v1", str(ctx)], env, timeout=60)
        run([kind_bin, "load", "docker-image", "local/echo:v1", "--name", CLUSTER_NAME], env, timeout=120)

        print("[kind] Deploying Pod + Service...", flush=True)
        manifest = root / "echo.yaml"
        manifest.write_text(
            "apiVersion: v1\n"
            "kind: Pod\n"
            "metadata:\n"
            "  name: echo\n"
            "  labels:\n"
            "    app: echo\n"
            "spec:\n"
            "  containers:\n"
            "  - name: echo\n"
            "    image: local/echo:v1\n"
            "    imagePullPolicy: Never\n"
            "    ports:\n"
            "    - containerPort: 8080\n"
            "---\n"
            "apiVersion: v1\n"
            "kind: Service\n"
            "metadata:\n"
            "  name: echo-svc\n"
            "spec:\n"
            "  selector:\n"
            "    app: echo\n"
            "  ports:\n"
            "  - port: 80\n"
            "    targetPort: 8080\n"
        )
        run([kubectl, "apply", "-f", str(manifest)], env, timeout=60)
        run([kubectl, "wait", "--for=condition=Ready", "pod/echo", "--timeout=90s"], env, timeout=120)
        svc_ip = run([kubectl, "get", "svc", "echo-svc", "-o", "jsonpath={.spec.clusterIP}"], env, timeout=30).stdout.strip()
        assert svc_ip, "empty ClusterIP"
        deadline = time.monotonic() + 15
        resp = ""
        last_err = ""
        while time.monotonic() < deadline:
            p = run([str(docker_shim), "exec", NODE_NAME, "curl", "-fsSL", "--max-time", "5", f"http://{svc_ip}/"], env, timeout=15, check=False)
            if p.returncode == 0:
                resp = p.stdout.strip()
                break
            last_err = p.stderr.strip() or p.stdout.strip()
            time.sleep(0.5)
        assert resp == "zctr-kind-ok", f"resp={resp!r} last_err={last_err!r}"
        print(f"[kind] Service HTTP verified via {svc_ip}: {resp}", flush=True)
    finally:
        if created:
            run([kind_bin, "delete", "cluster", "--name", CLUSTER_NAME], env, timeout=60, check=False)
        else:
            run([str(docker_shim), "rm", "-fv", NODE_NAME], env, timeout=30, check=False)
        run([str(docker_shim), "network", "rm", "kind"], env, timeout=30, check=False)

    # Zero-orphan verification.
    assert run([binary, "ps", "-aq"], env).stdout.strip() == ""
    assert run([binary, "volume", "ls", "-q"], env).stdout.strip() == ""
    assert run([binary, "network", "ls", "-q"], env).stdout.strip() == ""
    mountinfo = Path("/proc/self/mountinfo").read_text()
    assert str(root) not in mountinfo, f"residual mount under {root}"
    new_cgroups = snapshot_cgroups() - cgroups_before
    assert not new_cgroups, f"residual cgroup dirs: {sorted(new_cgroups)}"
    time.sleep(0.5)
    leaked = snapshot_pids() - before
    assert not leaked, f"leaked processes: {leaked}"
    print("Kind v0.33.0 E2E (create + load + Pod/Service HTTP + delete) passed with 0 orphans")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
