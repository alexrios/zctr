"""Test private IPv4 networks with real Linux namespaces and local DNS."""
import concurrent.futures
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
flags = ("--pull=never", "--userns=single", "--stop-timeout=0")
owned = set()


def z(*args, status=0):
    p = subprocess.run([binary, *args], capture_output=True, timeout=15, text=True)
    assert p.returncode == status, (args, p.returncode, p.stdout[-200:], p.stderr[-400:])
    return p.stdout.strip() if status == 0 else p.stderr


def net(*args, **opts):
    return z("network", *args, **opts)


def start(name, *args, serve=False):
    cmd = ("httpd", "-f", "-p", "8087", "-h", "/www") if serve else ("sleep", "120")
    cid = z("run", "-d", "--name", name, *flags, *args, "nettest", bb, *cmd)
    owned.add(cid)
    return cid


def remove(cid):
    z("rm", "-f", cid)
    owned.remove(cid)


def check(cid, name, expected=True):
    p = subprocess.run([binary, "exec", cid, bb, "wget", "-q", "-T", "2", "-O", "-",
                        "http://" + name + ":8087/"], timeout=6, capture_output=True)
    if expected:
        assert p.returncode == 0 and p.stdout == payload, (name, p.returncode, len(p.stdout), p.stderr)
    else:
        assert 0 < p.returncode < 125 and not p.stdout, p


def exercise(root):
    fs = root / "fs.tar"
    with tarfile.open(fs, "w") as tar:
        for name, data in (("bin/busybox", Path(shutil.which("busybox")).read_bytes()),
                           ("www/index.html", payload)):
            f = tarfile.TarInfo(name)
            f.size, f.mode = len(data), 0o755
            tar.addfile(f, io.BytesIO(data))
    z("import", fs, "nettest")
    for name in ("blue", "green"):
        net("create", "--internal", name)
    net("create", "unused")
    assert net("ls", "-q").splitlines() == ["blue", "green", "unused"]
    assert len(json.loads(net("ls", "--json"))) == 3
    net("create", "blue", status=125)
    net("create", "../bad", status=125)
    z("create", "--network=missing", "nettest", bb, "true", status=125)
    z("create", "--network=blue", "-p", "8087", "nettest", bb, "true", status=125)
    server = start("site", "--network=blue", "--network-alias=backend", serve=True)
    client = start("client", "--network=green")
    ip = json.loads(net("inspect", "blue"))["containers"][0]["ip"]
    assert "default" not in z("exec", client, bb, "ip", "route")
    check(client, "backend", False)
    check(client, ip, False)
    assert net("prune") == "unused"
    net("rm", "blue", status=125)
    pid = json.loads(z("inspect", client))["pid"]
    net("connect", "--alias", "visitor", "blue", client)
    check(client, "backend")
    check(client, "site.blue")
    assert "10.231." in z("exec", server, bb, "nslookup", "visitor")
    z("rename", server, "renamed")
    check(client, "site", False)
    check(client, "renamed")
    net("disconnect", "blue", client)
    assert pid == json.loads(z("inspect", client))["pid"]
    check(client, "backend", False)
    check(client, ip, False)
    net("connect", "green", server)
    check(client, "renamed")
    check(client, "backend", False)
    z("stop", server)
    check(client, "renamed", False)
    assert not json.loads(net("inspect", "blue"))["containers"][0]["active"]
    net("rm", "blue", status=125)
    z("start", server)
    check(client, "renamed")
    assert json.loads(net("inspect", "blue"))["containers"][0]["ip"] == ip
    remove(server)
    remove(client)
    assert net("prune").splitlines() == ["blue", "green"]

    net("create", "public")
    server = start("front", "--network=public", serve=True)
    client = start("ordinary")
    net("connect", "public", client)
    check(client, "front")
    net("disconnect", "public", client)
    check(client, "front", False)
    remove(client)
    remove(server)
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        ids = list(pool.map(lambda i: z("create", *flags, "--network=public", "--name", f"m{i}",
                                        "nettest", bb, "true"), range(8)))
    ips = [c["ip"] for c in json.loads(net("inspect", "public"))["containers"]]
    assert len(set(ips)) == 8
    for cid in ids:
        z("rm", cid)
    # Verify detached keep-id + named network exec stays in the container netns
    # and /etc/resolv.conf is world-readable (0644) for non-root users.
    nnp_active = "NoNewPrivs:\t1" in Path("/proc/self/status").read_text()
    if (not nnp_active and Path("/usr/bin/newuidmap").exists() and Path("/usr/bin/newgidmap").exists()
            and os.getuid() < 65536 and 0 < os.getgid() < 65536):
        kid = z("run", "-d", "--name", "kid", "--pull=never", "--stop-timeout=0",
                "--network=public", "--userns=keep-id", "nettest", bb, "sleep", "30")
        owned.add(kid)
        try:
            kpid = json.loads(z("inspect", kid))["pid"]
            host_ns = os.readlink("/proc/self/ns/net")
            ctr_ns = os.readlink(f"/proc/{kpid}/ns/net")
            exec_ns = z("exec", kid, bb, "readlink", "/proc/self/ns/net")
            assert exec_ns == ctr_ns and exec_ns != host_ns, (host_ns, ctr_ns, exec_ns)
            assert z("exec", kid, bb, "stat", "-c", "%a", "/etc/resolv.conf") == "644"
            z("exec", kid, bb, "cat", "/etc/resolv.conf")
        finally:
            remove(kid)
        # Privileged containers on an outbound user-defined network (e.g. kind nodes)
        # must still use 127.0.0.11 so peer container names resolve via local DNS.
        priv_a = z("run", "-d", "--name", "priv-a", "--pull=never", "--stop-timeout=0",
                   "--privileged", "--network=public", "nettest", bb, "sleep", "30")
        owned.add(priv_a)
        try:
            priv_b = z("run", "--rm", "--name", "priv-b", "--pull=never", "--stop-timeout=0",
                       "--privileged", "--network=public", "nettest", bb, "sh", "-ec",
                       "grep -q '127.0.0.11' /etc/resolv.conf && /bin/busybox nslookup priv-a")
            assert "10.231." in priv_b, priv_b
        finally:
            remove(priv_a)
    net("rm", "public")
    assert not list((root / "run/zctr/links").iterdir())
    assert not list((root / "run/zctr/containers").iterdir())
    assert not net("ls", "-q")


payload = bytes(range(256)) * 512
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
print("Network-scoped DNS, live membership, internal isolation, IPv4 transfers and cleanup passed")
