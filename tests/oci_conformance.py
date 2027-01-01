"""Verify zctr OCI spec conformance via opencontainers/runtime-tools.

Covers:
1. `oci-runtime-tool validate` across zctr's generated config.json profiles
   (normalizing only `ociVersion` -> 1.3.0 to match runtime-tools v0.9.0+ and
   `root.path` -> "rootfs" because zctr keeps config.json under state/<id>/).
2. `runtimetest` inside live zctr containers across the same profiles.
3. Rootless `zctr __oci` lifecycle check (`create`/`state`/`start`/`delete` +
   `--pid-file` + `runtimetest`), and optional `--run-validation` sweep of
   runtime-tools' rootless-compatible CLI `validation/*.t` tests.

Usage:
    python3 tests/oci_conformance.py zig-out/bin/zctr --runtime-tools /path/to/runtime-tools
    python3 tests/oci_conformance.py zig-out/bin/zctr --runtime-tools /path/to/runtime-tools --run-validation
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time


# Core CLI / lifecycle validation tests that apply directly to zctr __oci
# without requiring root privileges, cgroups v1, or unconfigured kernel LSMs.
CORE_CLI_VALIDATION_TESTS = (
    "config_updates_without_affect",
    "create",
    "default",
    "delete",
    "hooks_stdin",
    "kill",
    "kill_no_effect",
    "killsig",
    "start",
    "state",
)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", help="Path to zctr executable")
    parser.add_argument(
        "--runtime-tools",
        default=os.environ.get("OCI_RUNTIME_TOOLS", ""),
        help="Path to a built opencontainers/runtime-tools checkout (or $OCI_RUNTIME_TOOLS)",
    )
    parser.add_argument(
        "--run-validation",
        action="store_true",
        help="Also run core rootless CLI validation/*.t tests via zctr __oci",
    )
    return parser.parse_args()


def make_env(root):
    env = os.environ.copy()
    home = root / "home"
    home.mkdir(parents=True, exist_ok=True)
    env["HOME"] = str(home)
    for key, sub in (
        ("RUNTIME_DIR", "run"),
        ("CONFIG_HOME", "config"),
        ("DATA_HOME", "data"),
        ("CACHE_HOME", "cache"),
    ):
        p = root / sub
        p.mkdir(parents=True, exist_ok=True)
        env["XDG_" + key] = str(p)
    env.pop("ZCTR_CONFIG", None)
    return env


def ensure_tools(rt_dir):
    tool = rt_dir / "oci-runtime-tool"
    runtimetest = rt_dir / "runtimetest"
    rootfs_tar = rt_dir / "rootfs-amd64.tar.gz"
    if not tool.exists() or not runtimetest.exists():
        raise SystemExit(
            f"Missing oci-runtime-tool or runtimetest in {rt_dir}. "
            "Run `make tool runtimetest` inside runtime-tools first."
        )
    if not rootfs_tar.exists():
        raise SystemExit(f"Missing {rootfs_tar}")
    return tool, runtimetest, rootfs_tar


def can_private_userns(binary, env):
    p = subprocess.run([binary, "system", "info", "--json"], env=env, capture_output=True, text=True)
    if p.returncode != 0:
        return False
    info = json.loads(p.stdout)
    return (
        not info.get("no_new_privileges", True)
        and Path("/usr/bin/newuidmap").exists()
        and Path("/usr/bin/newgidmap").exists()
    )


def parse_tap(text):
    lines = text.splitlines()
    ok_c = sum(1 for line in lines if line.startswith("ok ") and "# SKIP" not in line)
    skip_c = sum(1 for line in lines if "# SKIP" in line)
    todo_c = sum(1 for line in lines if line.startswith("not ok ") and "# TODO" in line)
    fails = []
    i = 0
    while i < len(lines):
        if lines[i].startswith("not ok ") and "# TODO" not in lines[i]:
            block = [lines[i]]
            j = i + 1
            while j < len(lines) and (lines[j].startswith("  ") or lines[j] in ("  ---", "  ...")):
                block.append(lines[j])
                j += 1
            fails.append("\n".join(block))
            i = j
        else:
            i += 1
    return ok_c, skip_c, todo_c, fails


def run_profiles(binary, tool, runtimetest, rootfs_tar, root, env):
    rootfs = root / "rootfs"
    rootfs.mkdir()
    with tarfile.open(rootfs_tar) as tf:
        tf.extractall(rootfs)
    shutil.copy2(runtimetest, rootfs / "runtimetest")
    (rootfs / "runtimetest").chmod(0o755)
    for d in ("rt", "mnt", "run"):
        (rootfs / d).mkdir(exist_ok=True)
    host_mnt = root / "host_mnt"
    host_mnt.mkdir()
    (host_mnt / "hello").write_text("ok")

    private_ok = can_private_userns(binary, env)
    profiles = [
        ("default", ["--userns=single", "--network=none"], False),
        ("read-only-tmpfs", ["--read-only", "--tmpfs", "/run:mode=755,size=16m", "--network=none"], False),
        ("bind-mount", ["--userns=single", "-v", f"{host_mnt}:/mnt:ro", "--network=none"], False),
        ("seccomp-unconfined", ["--userns=single", "--security-opt", "seccomp=unconfined", "--network=none"], False),
        ("private", ["--userns=private", "--network=none"], True),
        ("keep-id", ["--userns=keep-id", "--network=none"], True),
        ("privileged", ["--privileged", "--cgroupns=private", "--network=none"], True),
        ("caps", ["--userns=private", "--cap-drop=ALL", "--cap-add=NET_BIND_SERVICE", "--cap-add=CHOWN", "--network=none"], True),
        ("sysctl-ulimit", ["--userns=private", "--sysctl", "net.ipv4.ip_unprivileged_port_start=0", "--ulimit", "nofile=1024:2048", "--network=none"], True),
        ("hostname-env-user", ["--userns=private", "--hostname", "myhost", "-e", "FOO=bar", "--user", "1000:1000", "--network=none"], True),
    ]

    for name, flags, needs_private in profiles:
        if needs_private and not private_ok:
            print(f"SKIP [{name}] (private userns unavailable)")
            continue
        rt_dir = root / f"rt_{name}"
        rt_dir.mkdir()
        (rt_dir / "config.json").write_text("{}")
        cname = f"oci-{name}"
        p = subprocess.run(
            [binary, "run", "-d", "--name", cname, *flags, "-v", f"{rt_dir}:/rt:ro",
             "--rootfs", str(rootfs), "/bin/sh", "-c", "sleep 30"],
            env=env, capture_output=True, text=True, timeout=30,
        )
        assert p.returncode == 0, f"[{name}] failed to start: {p.stderr}"
        try:
            cfg_path = max((root / "run").rglob("config.json"), key=lambda x: x.stat().st_mtime)
            cfg = json.loads(cfg_path.read_text())

            # 1. oci-runtime-tool validate (normalize only ociVersion + root.path).
            bundle_dir = root / f"bundle_{name}"
            (bundle_dir / "rootfs").mkdir(parents=True)
            cfg_v = dict(cfg)
            cfg_v["ociVersion"] = "1.3.0"
            cfg_v["root"] = dict(cfg["root"], path="rootfs")
            (bundle_dir / "config.json").write_text(json.dumps(cfg_v))
            vp = subprocess.run([str(tool), "validate", "--path", str(bundle_dir)], capture_output=True, text=True)
            assert vp.returncode == 0, f"[{name}] validate failed:\n{vp.stdout}{vp.stderr}"

            # 2. runtimetest inside container.
            cfg_rt = dict(cfg)
            cfg_rt["process"] = dict(cfg["process"], args=["/runtimetest", "--path=/rt"])
            (rt_dir / "config.json").write_text(json.dumps(cfg_rt))
            tp = subprocess.run([binary, "exec", cname, "/runtimetest", "--path=/rt"], env=env, capture_output=True, text=True, timeout=30)
            ok_c, skip_c, todo_c, fails = parse_tap(tp.stdout + tp.stderr)
            if name == "sysctl-ulimit":
                # Go's runtime raises RLIMIT_NOFILE soft limit on startup; verify directly via shell.
                fails = [f for f in fails if "has expected soft RLIMIT_NOFILE" not in f]
                up = subprocess.run(
                    [binary, "exec", cname, "/bin/sh", "-c", "ulimit -Sn; ulimit -Hn"],
                    env=env, capture_output=True, text=True, timeout=10,
                )
                assert up.returncode == 0 and up.stdout.strip() == "1024\n2048", repr((up.returncode, up.stdout, up.stderr))
            assert not fails, f"[{name}] runtimetest failures:\n" + "\n".join(fails)
            print(f"PASS [{name}] validate=OK runtimetest: ok={ok_c} skip={skip_c} todo={todo_c}")
        finally:
            subprocess.run([binary, "rm", "-f", cname], env=env, capture_output=True, timeout=15)


def run_oci_cli_smoke(binary, tool, runtimetest, rootfs_tar, root):
    bundle = root / "oci_smoke_bundle"
    oci_root = root / "oci_smoke_root"
    bundle.mkdir()
    oci_root.mkdir()
    with tarfile.open(rootfs_tar) as tf:
        tf.extractall(bundle)
    shutil.copy2(runtimetest, bundle / "runtimetest")
    (bundle / "runtimetest").chmod(0o755)
    cfg = json.loads(subprocess.check_output([str(tool), "generate", "--args", "/runtimetest", "--args", "--path=/"]))
    cfg["root"]["path"] = "."
    cfg["process"]["terminal"] = False
    cfg["linux"]["namespaces"].append({"type": "user"})
    cfg["linux"]["uidMappings"] = [{"containerID": 0, "hostID": os.getuid(), "size": 1}]
    cfg["linux"]["gidMappings"] = [{"containerID": 0, "hostID": os.getgid(), "size": 1}]
    cfg["linux"].pop("resources", None)
    for m in cfg["mounts"]:
        if m["destination"] == "/dev/pts":
            m["options"] = [o for o in m["options"] if not o.startswith("gid=")]
        if m["destination"] == "/sys":
            m["type"] = "bind"
            m["source"] = "/sys"
            m["options"] = ["rbind", "nosuid", "noexec", "nodev", "ro"]
    (bundle / "config.json").write_text(json.dumps(cfg))

    pid_file = root / "oci_smoke.pid"
    stdout_path = root / "oci_smoke.out"
    stderr_path = root / "oci_smoke.err"
    with stdout_path.open("wb") as out_f, stderr_path.open("wb") as err_f:
        p = subprocess.run(
            [binary, "__oci", "--root", str(oci_root), "create", "--bundle", str(bundle),
             "--pid-file", str(pid_file), "smoke"],
            stdout=out_f, stderr=err_f, timeout=15,
        )
    assert p.returncode == 0, f"__oci create failed: {stderr_path.read_text()}"
    try:
        st_raw = subprocess.check_output([binary, "__oci", "--root", str(oci_root), "state", "smoke"], text=True)
        st = json.loads(st_raw)
        assert st["status"] == "created", st
        assert st["pid"] == int(pid_file.read_text().strip()), (st, pid_file.read_text())

        sp = subprocess.run([binary, "__oci", "--root", str(oci_root), "start", "smoke"], capture_output=True, text=True, timeout=15)
        assert sp.returncode == 0, f"__oci start failed: {sp.stderr}"

        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            st = json.loads(subprocess.check_output([binary, "__oci", "--root", str(oci_root), "state", "smoke"], text=True))
            if st["status"] == "stopped":
                break
            time.sleep(0.1)
        assert st["status"] == "stopped", st

        ok_c, skip_c, todo_c, fails = parse_tap(stdout_path.read_text())
        assert not fails, "runtimetest via __oci failed:\n" + "\n".join(fails)
        print(f"PASS [__oci lifecycle] ok={ok_c} skip={skip_c} todo={todo_c}")
    finally:
        subprocess.run([binary, "__oci", "--root", str(oci_root), "delete", "-f", "smoke"], capture_output=True, timeout=15)


def run_cli_validation(binary, rt_dir, root):
    oci_root = root / "oci_val_root"
    oci_root.mkdir()
    shim = root / "zctr-oci"
    shim.write_text(f"#!/bin/sh\nexec {binary} __oci --root {oci_root} \"$@\"\n")
    shim.chmod(shim.stat().st_mode | stat.S_IXUSR)
    env = os.environ.copy()
    env["RUNTIME"] = str(shim)

    for name in CORE_CLI_VALIDATION_TESTS:
        exe = rt_dir / "validation" / name / f"{name}.t"
        if not exe.exists():
            raise SystemExit(f"Missing {exe}. Run `make validation-executables` inside {rt_dir}.")
        p = subprocess.run([str(exe)], cwd=str(rt_dir), env=env, capture_output=True, text=True, timeout=20)
        ok_c, skip_c, todo_c, fails = parse_tap(p.stdout + p.stderr)
        assert p.returncode == 0 and not fails and (ok_c > 0 or skip_c > 0), (
            f"validation/{name}.t failed (rc={p.returncode}, ok={ok_c}, fails={len(fails)}):\n"
            + "\n".join(fails[:5])
        )
        print(f"PASS [validation/{name}.t] ok={ok_c} skip={skip_c} todo={todo_c}")


def main():
    args = parse_args()
    binary = str(Path(args.binary).resolve())
    if not args.runtime_tools:
        print("Skipping OCI conformance checks (--runtime-tools or $OCI_RUNTIME_TOOLS not set)")
        return
    rt_dir = Path(args.runtime_tools).resolve()
    tool, runtimetest, rootfs_tar = ensure_tools(rt_dir)

    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        env = make_env(root)
        run_profiles(binary, tool, runtimetest, rootfs_tar, root, env)
        run_oci_cli_smoke(binary, tool, runtimetest, rootfs_tar, root)
        if args.run_validation:
            run_cli_validation(binary, rt_dir, root)
    print("OCI conformance checks passed")


if __name__ == "__main__":
    main()
