"""Side-by-side functional parity and latency/RSS benchmark vs local Docker."""
import argparse
import io
import json
import math
import os
from pathlib import Path
import shutil
import socket
import statistics
import subprocess
import sys
import tarfile
import tempfile
import time

sys.dont_write_bytecode = True


def summarize(samples):
    s = sorted(samples)
    p95 = s[max(0, math.ceil(0.95 * len(s)) - 1)]
    return {
        "n": len(s),
        "median_ms": round(statistics.median(s), 3),
        "p95_ms": round(p95, 3),
        "min_ms": round(s[0], 3),
        "max_ms": round(s[-1], 3),
    }


def timed(fn, rounds):
    vals = []
    for _ in range(rounds):
        t0 = time.perf_counter_ns()
        fn()
        vals.append((time.perf_counter_ns() - t0) / 1e6)
    return summarize(vals)


def http_unix(sock_path, method, path):
    req = f"{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".encode()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(15)
        s.connect(str(sock_path))
        s.sendall(req)
        chunks = []
        while True:
            b = s.recv(65536)
            if not b:
                break
            chunks.append(b)
    raw = b"".join(chunks)
    sep = raw.index(b"\r\n\r\n")
    status = int(raw[:sep].split(b"\r\n", 1)[0].split()[1])
    return status, raw[sep + 4 :]


def proc_rss_kib(pid):
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        if line.startswith("VmRSS:"):
            return int(line.split()[1])
    return None


def make_base_tar(path):
    bb = Path(shutil.which("busybox")).read_bytes()
    with tarfile.open(path, "w") as tf:
        ti = tarfile.TarInfo("bin/busybox")
        ti.size = len(bb)
        ti.mode = 0o755
        tf.addfile(ti, io.BytesIO(bb))


def bench_case_1(binary, samples):
    results = {"case": "case-1-docker-api", "samples": samples}
    docker_ver = subprocess.check_output(["docker", "version", "--format", "{{.Server.Version}}"], text=True).strip()
    zctr_ver = subprocess.check_output([binary, "version"], text=True).strip()
    results["docker_version"] = docker_ver
    results["zctr_version"] = zctr_ver

    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        env = os.environ.copy()
        for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
            p = root / sub
            p.mkdir(mode=0o700, parents=True, exist_ok=True)
            env["XDG_" + k] = str(p)
        env.pop("ZCTR_CONFIG", None)

        base_tar = root / "base.tar"
        make_base_tar(base_tar)
        tag = "local/bench-api:v1"
        subprocess.run([binary, "import", str(base_tar), tag], env=env, check=True, stdout=subprocess.DEVNULL)

        sock = root / "run/zctr/docker.sock"
        srv = subprocess.Popen([binary, "api", "serve", "--socket", str(sock)], env=env, stderr=subprocess.PIPE)
        try:
            deadline = time.monotonic() + 5
            while not sock.exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            assert sock.exists()

            # Parity checks via real docker CLI against zctr api serve
            dh = f"unix://{sock}"
            assert subprocess.check_output(["docker", "-H", dh, "version", "--format", "{{.Server.APIVersion}}"], text=True).strip() == "1.47"
            assert subprocess.check_output(["docker", "-H", dh, "info", "--format", "{{.Driver}}"], text=True).strip() == "overlayfs"

            # Warm API latency
            def z_ping():
                st, b = http_unix(sock, "GET", "/_ping")
                assert st == 200 and b == b"OK"

            def d_ping():
                st, b = http_unix("/var/run/docker.sock", "GET", "/_ping")
                assert st == 200 and b == b"OK"

            def z_ver():
                st, _ = http_unix(sock, "GET", "/version")
                assert st == 200

            def d_ver():
                st, _ = http_unix("/var/run/docker.sock", "GET", "/version")
                assert st == 200

            def z_cli_ver():
                subprocess.check_call(["docker", "-H", dh, "version", "--format", "{{.Server.Version}}"], stdout=subprocess.DEVNULL)

            def d_cli_ver():
                subprocess.check_call(["docker", "version", "--format", "{{.Server.Version}}"], stdout=subprocess.DEVNULL)

            def z_run_rm():
                subprocess.check_call([binary, "run", "--rm", "--network=none", "--pull=never", "--userns=single", tag, "/bin/busybox", "true"],
                                      env=env, stdout=subprocess.DEVNULL)

            subprocess.check_call(["docker", "import", str(base_tar), tag], stdout=subprocess.DEVNULL)
            try:
                def d_run_rm():
                    subprocess.check_call(["docker", "run", "--rm", "--network=none", tag, "/bin/busybox", "true"],
                                          stdout=subprocess.DEVNULL)

                z_ping(); d_ping(); z_ver(); d_ver(); z_run_rm(); d_run_rm()
                results["zctr_api_rss_kib"] = proc_rss_kib(srv.pid)
                results["metrics"] = {
                    "api_ping": {"zctr": timed(z_ping, samples), "docker": timed(d_ping, samples)},
                    "api_version": {"zctr": timed(z_ver, samples), "docker": timed(d_ver, samples)},
                    "docker_cli_version": {"zctr_api": timed(z_cli_ver, samples), "dockerd": timed(d_cli_ver, samples)},
                    "run_rm_true": {"zctr": timed(z_run_rm, samples), "docker": timed(d_run_rm, samples)},
                }
            finally:
                subprocess.run(["docker", "rmi", "-f", tag], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        finally:
            srv.terminate()
            srv.wait(timeout=5)
    return results


def bench_case_2(binary, samples):
    results = {"case": "case-2-buildkit", "samples": samples}
    docker_ver = subprocess.check_output(["docker", "version", "--format", "{{.Server.Version}}"], text=True).strip()
    zctr_ver = subprocess.check_output([binary, "version"], text=True).strip()
    results["docker_version"] = docker_ver
    results["zctr_version"] = zctr_ver

    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        env = os.environ.copy()
        for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
            p = root / sub
            p.mkdir(mode=0o700, parents=True, exist_ok=True)
            env["XDG_" + k] = str(p)
        env.pop("ZCTR_CONFIG", None)

        base_tar = root / "base.tar"
        bb = Path(shutil.which("busybox")).read_bytes()
        with tarfile.open(base_tar, "w") as tf:
            ti = tarfile.TarInfo("bin/busybox")
            ti.size = len(bb)
            ti.mode = 0o755
            tf.addfile(ti, io.BytesIO(bb))
            for link in ("sh", "cat", "wc", "echo"):
                sl = tarfile.TarInfo(f"bin/{link}")
                sl.type = tarfile.SYMTYPE
                sl.linkname = "busybox"
                tf.addfile(sl)
        base_tag = "local/bench-bk-base:v1"
        subprocess.run([binary, "import", str(base_tar), base_tag], env=env, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["docker", "import", str(base_tar), base_tag], check=True, stdout=subprocess.DEVNULL)

        ctx = root / "ctx"
        ctx.mkdir()
        (ctx / "app.txt").write_text("hello-buildkit\n")
        secret_file = root / "sec.txt"
        secret_file.write_text("bench-secret-payload")
        (ctx / "Dockerfile").write_text(f"""FROM {base_tag} AS builder
COPY app.txt /src/app.txt
FROM {base_tag}
COPY --link --from=builder /src/app.txt /app/app.txt
RUN --network=none --mount=type=cache,target=/var/cache/bk,id=bench \
    --mount=type=secret,id=tok,target=/run/secrets/tok \
    sh -ec 'echo cached > /var/cache/bk/item && wc -c < /run/secrets/tok > /slen'
""")
        dk_env = os.environ.copy()
        dk_env["DOCKER_BUILDKIT"] = "1"
        z_tag = "local/bench-bk-z:v1"
        d_tag = "local/bench-bk-d:v1"
        try:
            def z_cold():
                subprocess.check_call(
                    [binary, "build", "--no-cache", "--network=none", "--secret", f"id=tok,src={secret_file}", "-t", z_tag, str(ctx)],
                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

            def d_cold():
                subprocess.check_call(
                    ["docker", "build", "--no-cache", "--network=none", "--pull=false", "--secret", f"id=tok,src={secret_file}", "-t", d_tag, str(ctx)],
                    env=dk_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

            def z_warm():
                subprocess.check_call(
                    [binary, "build", "--network=none", "--secret", f"id=tok,src={secret_file}", "-t", z_tag, str(ctx)],
                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

            def d_warm():
                subprocess.check_call(
                    ["docker", "build", "--network=none", "--pull=false", "--secret", f"id=tok,src={secret_file}", "-t", d_tag, str(ctx)],
                    env=dk_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

            # Warm once so Docker has imported base layers in buildkit cache
            z_cold(); d_cold(); z_warm(); d_warm()
            results["metrics"] = {
                "build_cold_nocache_secret_cache": {"zctr": timed(z_cold, min(samples, 7)), "docker_buildkit": timed(d_cold, min(samples, 7))},
                "build_warm_cached_link_secret": {"zctr": timed(z_warm, samples), "docker_buildkit": timed(d_warm, samples)},
            }
        finally:
            for t in (d_tag, base_tag):
                subprocess.run(["docker", "rmi", "-f", t], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return results


def bench_case_3(binary, samples):
    results = {"case": "case-3-compose", "samples": samples}
    docker_ver = subprocess.check_output(["docker", "compose", "version", "--short"], text=True).strip()
    zctr_ver = subprocess.check_output([binary, "version"], text=True).strip()
    results["docker_compose_version"] = docker_ver
    results["zctr_version"] = zctr_ver

    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        env = os.environ.copy()
        for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
            p = root / sub
            p.mkdir(mode=0o700, parents=True, exist_ok=True)
            env["XDG_" + k] = str(p)
        env.pop("ZCTR_CONFIG", None)
        env["BENCH_SECRET"] = "compose-bench-secret"

        base_tar = root / "base.tar"
        bb = Path(shutil.which("busybox")).read_bytes()
        with tarfile.open(base_tar, "w") as tf:
            ti = tarfile.TarInfo("bin/busybox")
            ti.size = len(bb)
            ti.mode = 0o755
            tf.addfile(ti, io.BytesIO(bb))
            for link in ("sh", "sleep", "cat"):
                sl = tarfile.TarInfo(f"bin/{link}")
                sl.type = tarfile.SYMTYPE
                sl.linkname = "busybox"
                tf.addfile(sl)
        tag = "local/bench-ce:v1"
        subprocess.run([binary, "import", str(base_tar), tag], env=env, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["docker", "import", str(base_tar), tag], check=True, stdout=subprocess.DEVNULL)

        proj = root / "proj"
        proj.mkdir()
        (proj / "app.cfg").write_text("bench=true\n")
        (proj / "compose.yaml").write_text(f"""configs:
  app_cfg:
    file: ./app.cfg
secrets:
  api_tok:
    environment: BENCH_SECRET
services:
  app:
    image: {tag}
    stop_grace_period: 0s
    command: ["/bin/sleep", "60"]
    configs:
      - source: app_cfg
        target: /etc/app.cfg
    secrets:
      - api_tok
  debug:
    image: {tag}
    profiles: [debug]
    command: ["/bin/sleep", "60"]
""")
        (proj / "override.yaml").write_text("""services:
  app:
    labels:
      bench.override: "1"
""")
        base_args = ["-p", "zbench", "-f", "compose.yaml", "-f", "override.yaml"]
        try:
            def z_cfg():
                subprocess.check_call([binary, "compose", *base_args, "config", "-q"], env=env, cwd=proj, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            def d_cfg():
                subprocess.check_call(["docker", "compose", *base_args, "config", "-q"], env=env, cwd=proj, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            def z_up_down():
                subprocess.check_call([binary, "compose", *base_args, "up", "-d"], env=env, cwd=proj, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                subprocess.check_call([binary, "compose", *base_args, "down"], env=env, cwd=proj, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            def d_up_down():
                subprocess.check_call(["docker", "compose", *base_args, "up", "-d"], env=env, cwd=proj, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                subprocess.check_call(["docker", "compose", *base_args, "down"], env=env, cwd=proj, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            z_cfg(); d_cfg(); z_up_down(); d_up_down()
            results["metrics"] = {
                "compose_config_quiet": {"zctr": timed(z_cfg, samples), "docker_compose": timed(d_cfg, samples)},
                "compose_up_down_cfg_secret_override": {"zctr": timed(z_up_down, min(samples, 7)), "docker_compose": timed(d_up_down, min(samples, 7))},
            }
        finally:
            subprocess.run(["docker", "compose", *base_args, "down", "-v"], env=env, cwd=proj, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run(["docker", "rmi", "-f", tag], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return results


def bench_case_4(binary, samples):
    results = {"case": "case-4-networking", "samples": samples}
    docker_ver = subprocess.check_output(["docker", "version", "--format", "{{.Server.Version}}"], text=True).strip()
    zctr_ver = subprocess.check_output([binary, "version"], text=True).strip()
    results["docker_version"] = docker_ver
    results["zctr_version"] = zctr_ver

    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        env = os.environ.copy()
        for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
            p = root / sub
            p.mkdir(mode=0o700, parents=True, exist_ok=True)
            env["XDG_" + k] = str(p)
        env.pop("ZCTR_CONFIG", None)

        base_tar = root / "base.tar"
        bb = Path(shutil.which("busybox")).read_bytes()
        with tarfile.open(base_tar, "w") as tf:
            ti = tarfile.TarInfo("bin/busybox")
            ti.size = len(bb)
            ti.mode = 0o755
            tf.addfile(ti, io.BytesIO(bb))
            for link in ("sh", "wget", "sleep"):
                sl = tarfile.TarInfo(f"bin/{link}")
                sl.type = tarfile.SYMTYPE
                sl.linkname = "busybox"
                tf.addfile(sl)
        tag = "local/bench-net46:v1"
        subprocess.run([binary, "import", str(base_tar), tag], env=env, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["docker", "import", str(base_tar), tag], check=True, stdout=subprocess.DEVNULL)

        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.bind(("0.0.0.0", 0))
        srv.listen(32)
        port = srv.getsockname()[1]
        import threading
        stop = threading.Event()
        def serve():
            srv.settimeout(0.2)
            while not stop.is_set():
                try:
                    c, _ = srv.accept()
                    c.settimeout(1.0)
                    try:
                        c.recv(1024)
                    except OSError:
                        pass
                    c.sendall(b"HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok")
                    c.close()
                except socket.timeout:
                    continue
                except OSError:
                    break
        th = threading.Thread(target=serve, daemon=True)
        th.start()
        try:
            def z_net_cycle():
                subprocess.check_call([binary, "network", "create", "--internal", "zbench-net"], env=env, stdout=subprocess.DEVNULL)
                subprocess.check_call([binary, "network", "rm", "zbench-net"], env=env, stdout=subprocess.DEVNULL)

            def d_net_cycle():
                subprocess.check_call(["docker", "network", "create", "--internal", "dbench-net"], stdout=subprocess.DEVNULL)
                subprocess.check_call(["docker", "network", "rm", "dbench-net"], stdout=subprocess.DEVNULL)

            def z_hg():
                subprocess.check_call(
                    [binary, "run", "--rm", "--pull=never", "--userns=single", "--add-host", "host.docker.internal:host-gateway",
                     tag, "/bin/wget", "-q", "-T", "3", "-O", "/dev/null", f"http://host.docker.internal:{port}/"],
                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

            def d_hg():
                subprocess.check_call(
                    ["docker", "run", "--rm", "--add-host", "host.docker.internal:host-gateway",
                     tag, "/bin/wget", "-q", "-T", "3", "-O", "/dev/null", f"http://host.docker.internal:{port}/"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

            z_net_cycle(); d_net_cycle(); z_hg(); d_hg()
            results["metrics"] = {
                "network_create_rm": {"zctr": timed(z_net_cycle, samples), "docker": timed(d_net_cycle, samples)},
                "run_host_gateway_http": {"zctr": timed(z_hg, min(samples, 7)), "docker": timed(d_hg, min(samples, 7))},
            }
        finally:
            stop.set()
            srv.close()
            th.join(timeout=5)
            subprocess.run(["docker", "network", "rm", "dbench-net"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run(["docker", "rmi", "-f", tag], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return results


def bench_case_5(binary, samples):
    results = {"case": "case-5-ci-trust", "samples": samples}
    docker_ver = subprocess.check_output(["docker", "version", "--format", "{{.Server.Version}}"], text=True).strip()
    zctr_ver = subprocess.check_output([binary, "version"], text=True).strip()
    results["docker_version"] = docker_ver
    results["zctr_version"] = zctr_ver

    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        env = os.environ.copy()
        for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
            p = root / sub
            p.mkdir(mode=0o700, parents=True, exist_ok=True)
            env["XDG_" + k] = str(p)
        env.pop("ZCTR_CONFIG", None)

        shim = root / "docker"
        shim.symlink_to(binary)
        base_tar = root / "base.tar"
        bb = Path(shutil.which("busybox")).read_bytes()
        with tarfile.open(base_tar, "w") as tf:
            ti = tarfile.TarInfo("bin/busybox")
            ti.size = len(bb)
            ti.mode = 0o755
            tf.addfile(ti, io.BytesIO(bb))
        tag = "local/bench-shim:v1"
        subprocess.run([binary, "import", str(base_tar), tag], env=env, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["docker", "import", str(base_tar), tag], check=True, stdout=subprocess.DEVNULL)

        ctx = root / "ctx"
        ctx.mkdir()
        (ctx / "Dockerfile").write_text(f"FROM {tag}\nLABEL bench=shim\n")
        dk_env = os.environ.copy()
        dk_env["DOCKER_BUILDKIT"] = "1"
        try:
            def z_ver():
                subprocess.check_call([str(shim), "version", "--format", "{{json .}}"], env=env, stdout=subprocess.DEVNULL)

            def d_ver():
                subprocess.check_call(["docker", "version", "--format", "{{json .}}"], stdout=subprocess.DEVNULL)

            def z_run():
                subprocess.check_call([str(shim), "run", "--rm", "--network=none", "--pull=never", "--userns=single", tag, "/bin/busybox", "true"],
                                      env=env, stdout=subprocess.DEVNULL)

            def d_run():
                subprocess.check_call(["docker", "run", "--rm", "--network=none", tag, "/bin/busybox", "true"], stdout=subprocess.DEVNULL)

            def z_bx():
                subprocess.check_call([str(shim), "buildx", "build", "--load", "--network=none", "-t", "local/bench-bx-z:v1", str(ctx)],
                                      env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            def d_bx():
                subprocess.check_call(["docker", "buildx", "build", "--load", "--network=none", "--pull=false", "-t", "local/bench-bx-d:v1", str(ctx)],
                                      env=dk_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            z_ver(); d_ver(); z_run(); d_run(); z_bx(); d_bx()
            results["metrics"] = {
                "shim_version_json": {"zctr_shim": timed(z_ver, samples), "docker": timed(d_ver, samples)},
                "shim_run_rm_true": {"zctr_shim": timed(z_run, samples), "docker": timed(d_run, samples)},
                "shim_buildx_build_cached": {"zctr_shim": timed(z_bx, min(samples, 7)), "docker_buildx": timed(d_bx, min(samples, 7))},
            }
        finally:
            for t in ("local/bench-bx-d:v1", tag):
                subprocess.run(["docker", "rmi", "-f", t], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--case", choices=["1", "2", "3", "4", "5"], required=True)
    parser.add_argument("--samples", type=int, default=15)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    fn = {"1": bench_case_1, "2": bench_case_2, "3": bench_case_3, "4": bench_case_4, "5": bench_case_5}[args.case]
    res = fn(str(args.binary.resolve()), args.samples)
    text = json.dumps(res, indent=2) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(text)
    print(text, end="")


if __name__ == "__main__":
    main()
