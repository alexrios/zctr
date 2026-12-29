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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--case", choices=["1"], required=True)
    parser.add_argument("--samples", type=int, default=15)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    res = bench_case_1(str(args.binary.resolve()), args.samples)
    text = json.dumps(res, indent=2) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(text)
    print(text, end="")


if __name__ == "__main__":
    main()
