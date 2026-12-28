"""Measure end-to-end zctr CLI latency, including process startup and cleanup.

No persistent state or remote registry is used. Pass --registry to measure
a real loopback transfer with docker-registry and a throwaway htpasswd file.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import io
import json
import math
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys
import tarfile
import tempfile
import time

sys.dont_write_bytecode = True
MIB = 1024 * 1024
TAG = "local/bench:latest"


def fixture(folder, megabytes=8, entries=512):
    path = folder / "root.tar"
    with tarfile.open(path, "w", format=tarfile.USTAR_FORMAT) as archive:
        def add(name, data, mode=0o644):
            member = tarfile.TarInfo(name)
            member.size = len(data)
            member.mode = mode
            archive.addfile(member, io.BytesIO(data))
        add("bin/busybox", Path(shutil.which("busybox")).read_bytes(), 0o755)
        add("large", b"x" * (megabytes * MIB))
        for i in range(entries):
            add(f"files/{i:04}", str(i).encode())
    return path


def isolated(root):
    env = os.environ.copy()
    for key, part in (("RUNTIME_DIR", "runtime"), ("DATA_HOME", "data"),
                      ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        path = root / part
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        env["XDG_" + key] = str(path)
    for key in ("ZCTR_CONFIG", "ZCTR_QUIET"):
        env.pop(key, None)
    return env


def elapsed(command):
    start = time.perf_counter_ns()
    result = command()
    return (time.perf_counter_ns() - start) / 1e6, result


def summarize(values):
    return {"median_ms": round(statistics.median(values), 3),
            "p95_ms": round(sorted(values)[math.ceil(.95 * len(values)) - 1], 3),
            "samples_ms": [round(x, 3) for x in values]}


def proc(pid):
    base = Path("/proc") / str(pid)
    status = dict(line.split(":", 1) for line in (base / "status").read_text().splitlines())
    result = {"name": status["Name"].strip(), "rss_kib": int(status["VmRSS"].split()[0])}
    try:
        rollup = (base / "smaps_rollup").read_text().splitlines()
        for key in ("Rss", "Pss"):
            result[key.lower() + "_kib"] = int(next(line.split()[1] for line in rollup if line.startswith(key + ":")))
    except PermissionError:
        result["pss_kib"] = None
    return int(status["PPid"]), result


def process_tree(pid):
    parent, workload = proc(pid)
    runtime = parent
    helpers = []
    while parent > 1:
        supervisor = parent
        parent, info = proc(supervisor)
        helpers.append(info)
        if info["name"] == "zctr-watch":
            break
        assert len(helpers) < 6, helpers
    assert helpers[-1]["name"] == "zctr-watch"
    children = Path(f"/proc/{supervisor}/task/{supervisor}/children").read_text().split()
    for child in children:
        if int(child) not in (pid, runtime):
            helpers.append(proc(int(child))[1])
    return {"workload": workload, "helpers": helpers}


class Bench:
    def __init__(self, binary, root, samples, count):
        self.binary = str(binary)
        self.root = root
        self.env = isolated(root)
        self.samples = samples
        self.count = count
        self.results = {}
        self.processes = {}
        self.archive = fixture(root)
        self.common = ("--network=none", "--pull=never", "--userns=single")

    def z(self, *args, env=None, stdin=None, raw=False):
        p = subprocess.run([self.binary, *args], env=env or self.env, timeout=120,
                           capture_output=True, input=stdin)
        if p.returncode:
            raise AssertionError((args[:2], p.returncode, p.stderr[-500:]))
        return p.stdout if raw else p.stdout.decode().strip()

    def record(self, label, values):
        self.results[label] = summarize(values)
        print(label, self.results[label]["median_ms"], "ms", file=sys.stderr, flush=True)

    def measure(self, label, command, rounds=None):
        self.record(label, [elapsed(command)[0] for _ in range(rounds or self.samples)])

    @contextmanager
    def container(self, *args):
        cid = self.z(*args)
        try:
            yield cid
        finally:
            self.z("rm", "-f", cid)

    def transfers(self):
        from registry import local_registry, password, user
        with local_registry(self.root) as host:
            config = self.root / "config/zctr"
            config.mkdir(mode=0o700, exist_ok=True)
            (config / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))
            self.z("login", host, "-u", user, "--password-stdin", stdin=(password + "\n").encode())
            ref = f"{host}/bench/fixture:latest"
            self.z("tag", TAG, ref)
            self.z("push", ref)
            cold, first, warm = [], [], []
            for i in range(min(5, self.samples)):
                env = dict(self.env, XDG_CACHE_HOME=str(self.root / f"fresh{i}"))
                cold.append(elapsed(lambda: self.z("pull", ref, env=env))[0])
                def start():
                    return self.z("run", "--rm", *self.common, ref, "/bin/busybox", "true", env=env)
                first.append(elapsed(start)[0])
                warm.append(elapsed(start)[0])
            self.record("loopback_pull", cold)
            self.record("first_run_after_pull", first)
            self.record("repeat_run_after_pull", warm)
            self.z("logout", host)

    def imports(self):
        # Empty stores include descriptor publication, extraction and indexing.
        durations = []
        for i in range(min(5, self.samples)):
            env = isolated(self.root / f"import-{i}")
            durations.append(elapsed(lambda: self.z("import", self.archive, TAG, env=env))[0])
        self.record("cold_import", durations)

    def launch(self):
        def start():
            return self.z("run", "--rm", *self.common, TAG, "/bin/busybox", "true")
        start()
        self.measure("warm_run", start)
        with ThreadPoolExecutor(max_workers=4) as pool:
            def four():
                assert list(pool.map(lambda _: start(), range(4))) == [""] * 4
            self.measure("four_concurrent_runs", four)
        for mode in ("none", "pasta"):
            with self.container("run", "-d", "--network", mode, "--pull=never", "--userns=single",
                                TAG, "/bin/busybox", "sleep", "120") as cid:
                pid = json.loads(self.z("inspect", cid))["pid"]
                self.processes[mode] = process_tree(pid)
                if mode == "none":
                    self.measure("exec", lambda: self.z("exec", cid, "/bin/busybox", "true"))

    def operations(self):
        payload = self.root / "file"
        payload.write_bytes(b"z" * (4 * MIB))
        target = self.root / "readback"
        with self.container("create", *self.common, TAG, "/bin/busybox", "true") as cid:
            def copy():
                self.z("cp", payload, cid + ":/copied")
                self.z("cp", cid + ":/copied", target)
                target.unlink()
            self.measure("copy_roundtrip_4mib", copy)
            self.z("cp", cid + ":/copied", target)
            assert payload.read_bytes() == target.read_bytes()
        durations, reads = [], []
        for _ in range(self.samples):
            start = time.perf_counter_ns()
            with self.container("run", "-d", *self.common, "--log-max-size=8m", TAG, "/bin/busybox",
                                "head", "-c", str(4 * MIB), "/dev/zero") as cid:
                assert self.z("wait", cid) == "0"
                durations.append((time.perf_counter_ns() - start) / 1e6)
                duration, output = elapsed(lambda: self.z("logs", cid, raw=True))
                assert output == bytes(4 * MIB)
                reads.append(duration)
        self.record("capture_4mib_including_start", durations)
        self.record("replay_4mib", reads)
        context = self.root / "build"
        context.mkdir()
        (context / "Containerfile").write_text("FROM local/bench:latest\nCOPY input /data\n"
                                               'RUN ["/bin/busybox","cp","/data","/result"]\n')
        (context / "input").write_text("build-cache")
        def build(*args):
            return self.z("build", "-t", "local/built", "--pull=never", "--network=none", *args, context)
        digest = build()
        self.measure("uncached_build", lambda: build("--no-cache"), min(self.samples, 5))
        self.measure("cached_build", build)
        assert build() == digest
        self.z("builder", "prune")

    def metadata(self):
        ids = []
        for n in range(self.count):
            ids.append(self.z("create", "--name", f"bench-{n}", *self.common, TAG, "/bin/busybox", "true"))
        self.measure("inspect_full_id", lambda: self.z("inspect", ids[-1]))
        self.measure("inspect_name", lambda: self.z("inspect", f"bench-{self.count - 1}"))
        self.measure("list", lambda: self.z("ps", "-a"))
        self.measure("gc_scan", lambda: self.z("gc", "--dry-run"))
        self.measure("warm_run_with_definitions", lambda: self.z("run", "--rm", *self.common,
                                                               TAG, "/bin/busybox", "true"))
        assert len(json.loads(self.z("ps", "-a", "--json"))) == self.count
        for cid in ids:
            self.z("rm", cid)
        assert not self.z("ps", "-aq")

    def run(self, registry, baseline):
        if baseline:
            root = self.root / "empty-root"
            for folder in ("bin", "proc", "dev", "tmp"):
                (root / folder).mkdir(parents=True)
            shutil.copyfile(shutil.which("busybox"), root / "bin/busybox")
            (root / "bin/busybox").chmod(0o755)
            for label, exe in (("original_rootfs", baseline), ("current_rootfs", self.binary)):
                env = isolated(self.root / label)
                def launch():
                    subprocess.run([exe, "run", "--rm", "--rootfs", root, "/bin/busybox", "true"],
                                   env=env, capture_output=True, timeout=20, check=True)
                launch()
                self.measure(label, launch)
        self.imports()
        self.z("import", self.archive, TAG)
        if registry:
            self.transfers()
        self.launch()
        self.operations()
        self.metadata()
        self.z("rmi", TAG)
        self.z("rmi", "local/built")
        if registry:
            for row in json.loads(self.z("images", "--json")):
                self.z("rmi", row["reference"])
        self.measure("gc_reclaim", lambda: self.z("gc"), 1)
        assert not list((self.root / "runtime/zctr/containers").iterdir())
        assert not list((self.root / "data/zctr/containers").iterdir())
        with self.archive.open("rb") as f:
            digest = hashlib.file_digest(f, "sha256").hexdigest()
        return {"version": json.loads(self.z("version", "--json")), "kernel": platform.release(),
                "affinity": sorted(os.sched_getaffinity(0)),
                "fixture_bytes": self.archive.stat().st_size,
                "fixture_sha256": digest,
                "definitions": self.count, "samples": self.samples, "timings": self.results,
                "processes": self.processes}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("binary", type=Path)
    p.add_argument("--baseline", type=Path, help="original zctr executable for a local rootfs comparison")
    p.add_argument("--registry", action="store_true")
    p.add_argument("--samples", type=int, default=11)
    p.add_argument("--containers", type=int, default=64)
    args = p.parse_args()
    if args.samples < 1 or args.containers < 1:
        p.error("samples and containers must be positive")
    with tempfile.TemporaryDirectory() as tmp:
        bench = Bench(args.binary.resolve(), Path(tmp), args.samples, args.containers)
        try:
            print(json.dumps(bench.run(args.registry, args.baseline), indent=2))
        finally:
            for bundle in (bench.root / "runtime/zctr/containers").glob("?" * 32):
                bench.z("rm", "-f", bundle.name)


if __name__ == "__main__":
    main()
