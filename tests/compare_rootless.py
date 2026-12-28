"""Optional CLI launch comparison. Never connect to a pre-existing daemon."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from benchmark import elapsed, fixture, isolated, summarize

tag = "localhost/zctr-bench:v1"


def environment(root):
    env = {k: v for k, v in isolated(root).items() if k.startswith("XDG_") and v.startswith(str(root))}
    env.update(PATH=os.environ["PATH"] + ":/usr/sbin:/sbin", HOME=str(root), LANG="C.UTF-8")
    return env


def call(env, *args):
    p = subprocess.run(args, env=env, capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        raise RuntimeError(f"{args[0]} failed ({p.returncode}): {p.stderr[-1200:]}")
    return p.stdout.strip()


def measure(env, archive, samples, base, extra=()):
    call(env, *base, "import", archive, tag)
    def start():
        return call(env, *base, "run", "--rm", "--network=none", *extra, tag, "/bin/busybox", "true")
    try:
        assert start() == ""
        return summarize([elapsed(start)[0] for _ in range(samples)])
    finally:
        call(env, *base, "rmi", tag)


@contextmanager
def docker(root, env):
    endpoint = "unix://" + str(root / "runtime/engine.sock")
    cmd = ["docker", "--host", endpoint]
    with (root / "daemon.log").open("wb") as log:
        child = subprocess.Popen(["dockerd-rootless.sh", "--host", endpoint,
                                  "--data-root", root / "data", "--exec-root", root / "runtime/exec",
                                  "--pidfile", root / "runtime/daemon.pid", "--bridge=none",
                                  "--exec-opt=native.cgroupdriver=cgroupfs", "--storage-driver=overlay2"], env=env, stdin=subprocess.DEVNULL,
                                 stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 30
            while True:
                if child.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError((root / "daemon.log").read_text()[-1200:])
                try:
                    security = call(env, *cmd, "info", "--format", "{{json .SecurityOptions}}")
                except RuntimeError:
                    time.sleep(.2)
                    continue
                if "name=rootless" not in security:
                    raise RuntimeError("Docker did not confirm rootless operation")
                break
            yield cmd
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(30)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--samples", default=21, type=int)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("samples must be positive")
    if not os.getuid() or "NoNewPrivs:\t1" in Path("/proc/self/status").read_text():
        parser.error("Use a normal user session that permits subordinate ID helpers")
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        archive = fixture(root)
        binary = str(args.binary.resolve())
        result = {}
        env = environment(root / "zctr")
        result["zctr"] = measure(env, archive, args.samples, [binary], ["--pull=never"])
        if shutil.which("podman"):
            folder = root / "podman"
            env = environment(folder)
            cmd = ["podman", "--root", folder / "data", "--runroot", folder / "runtime/run",
                   "--tmpdir", folder / "runtime/tmp", "--storage-driver=overlay",
                   "--cgroup-manager=cgroupfs", "--events-backend=file", "--runtime=crun"]
            if call(env, *cmd, "info", "--format", "{{.Host.Security.Rootless}}") != "true":
                raise RuntimeError("Podman did not confirm rootless operation")
            result["podman"] = measure(env, archive, args.samples, cmd, ["--pull=never"])
            result["podman"]["version"] = call(env, "podman", "--version")
        if shutil.which("docker") and shutil.which("dockerd-rootless.sh"):
            folder = root / "docker"
            env = environment(folder)
            with docker(folder, env) as cmd:
                result["docker"] = measure(env, archive, args.samples, cmd, ["--pull=never"])
                result["docker"]["version"] = call(env, *cmd, "version", "--format", "{{.Server.Version}}")
        print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
