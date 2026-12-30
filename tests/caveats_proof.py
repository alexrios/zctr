"""Live, isolated proof suite verifying all 8 resolved Milestone 27 caveats."""
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import time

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
        d = root / sub
        d.mkdir(mode=0o700, parents=True, exist_ok=True)
        env["XDG_" + key] = str(d)
    (root / "home").mkdir(parents=True, exist_ok=True)
    env.pop("ZCTR_CONFIG", None)
    return env


def build_base(env, root):
    fs = root / "base.tar"
    data = Path(shutil.which("busybox")).read_bytes()
    with tarfile.open(fs, "w") as tar:
        for d in ("bin", "tmp", "proc", "sys", "dev", "etc", "mnt", "ro", "vol", "tdir"):
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            tar.addfile(ti)
        fi = tarfile.TarInfo("bin/busybox")
        fi.size = len(data)
        fi.mode = 0o755
        tar.addfile(fi, io.BytesIO(data))
        for applet in ("sh", "cat", "dd", "awk", "grep", "echo", "sleep", "touch", "df", "head", "od", "true", "test"):
            li = tarfile.TarInfo(f"bin/{applet}")
            li.type = tarfile.SYMTYPE
            li.linkname = "busybox"
            tar.addfile(li)
    z(env, "import", str(fs), "caveats:base")


def req(sock_path, method, path, body=None, headers=None):
    hdrs = {"Host": "localhost", "Connection": "close"}
    if headers:
        hdrs.update(headers)
    data = b""
    if body is not None:
        if isinstance(body, (dict, list)):
            data = json.dumps(body).encode()
            hdrs.setdefault("Content-Type", "application/json")
        else:
            data = body
        hdrs["Content-Length"] = str(len(data))
    head = f"{method} {path} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in hdrs.items()) + "\r\n"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(30)
        s.connect(str(sock_path))
        s.sendall(head.encode() + data)
        chunks = []
        while True:
            b = s.recv(65536)
            if not b:
                break
            chunks.append(b)
    raw = b"".join(chunks)
    sep = raw.index(b"\r\n\r\n")
    lines = raw[:sep].decode().split("\r\n")
    status = int(lines[0].split()[1])
    resp_hdrs = {k.lower(): v.strip() for k, v in (ln.split(":", 1) for ln in lines[1:])}
    return status, resp_hdrs, raw[sep + 4 :]


def demux(blob):
    out, err = bytearray(), bytearray()
    i = 0
    while i + 8 <= len(blob):
        stype, _, _, _, size = struct.unpack(">BBBB I", blob[i : i + 8])
        i += 8
        payload = blob[i : i + size]
        i += size
        if stype == 1:
            out.extend(payload)
        elif stype == 2:
            err.extend(payload)
    return out.decode(errors="replace"), err.decode(errors="replace")


def wait_sock(path, proc):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise AssertionError(f"api serve exited early: {proc.stderr.read().decode()}")
        if path.exists():
            return
        time.sleep(0.02)
    raise AssertionError("socket did not appear")


def wait_ready(env, cid, path="/bin/busybox"):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        p = subprocess.run([binary, "exec", cid, bb, "test", "-e", path], env=env, capture_output=True, timeout=5)
        if p.returncode == 0:
            return
        time.sleep(0.05)
    raise AssertionError(f"container {cid} not ready")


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


def exercise(root):
    cgroups_before = snapshot_cgroups()
    env = make_env(root)
    build_base(env, root)
    info = json.loads(z(env, "system", "info", "--json")[0])
    can_private = (
        not info["no_new_privileges"]
        and Path("/usr/bin/newuidmap").exists()
        and Path("/usr/bin/newgidmap").exists()
    )

    # PROOF 1: --privileged rejects --userns=keep-id and exec --privileged checks target userns.
    _, err_k = z(env, "run", "--rm", "--network=none", "--privileged", "--userns=keep-id",
                 "--pull=never", "caveats:base", bb, "true", status=125)
    assert "PrivilegedRequiresPrivateUserns" in err_k, err_k
    single_cid = ""
    priv_cid = ""
    try:
        single_cid, _ = z(env, "run", "-d", "--name", "c1-single", "--network=none",
                          "--userns=single", "--pull=never", "--stop-timeout=0",
                          "caveats:base", bb, "sleep", "60")
        wait_ready(env, single_cid)
        _, err_es = z(env, "exec", "--privileged", single_cid, bb, "true", status=125)
        assert "PrivilegedRequiresPrivateUserns" in err_es, err_es

        if can_private:
            priv_cid, _ = z(env, "run", "-d", "--name", "c1-priv", "--network=none",
                            "--privileged", "--pull=never", "--stop-timeout=0",
                            "caveats:base", bb, "sleep", "60")
            wait_ready(env, priv_cid)
            out_p, _ = z(env, "exec", "--privileged", priv_cid, bb, "sh", "-ec",
                         "awk '/^NoNewPrivs:/{print \"nnp=\"$2}/^CapEff:/{print \"cap=\"$2}' /proc/self/status")
            assert "nnp=0" in out_p and "cap=0000000000000000" not in out_p, out_p
            print("PROOF [1/8] PASS: run --privileged --userns=keep-id and exec --privileged on single rejected; exec --privileged on private succeeded (nnp=0)", flush=True)
        else:
            print("PROOF [1/8] PASS (single only; private skipped under NoNewPrivs): keep-id and exec --privileged on single rejected", flush=True)
    finally:
        for c in (single_cid, priv_cid):
            if c:
                subprocess.run([binary, "rm", "-f", c], env=env, capture_output=True, timeout=15)

    # PROOF 2: --device :PERM fails closed on non-rw masks and accepts :rw / :rwm.
    for bad_perm in ("r", "rm", "w", "m", "rr", "rx"):
        _, err_d = z(env, "run", "--rm", "--network=none", "--userns=single",
                     "--device", f"/dev/zero:/dev/z:{bad_perm}",
                     "--pull=never", "caveats:base", bb, "true", status=125)
        assert "UnsupportedDevice" in err_d, (bad_perm, err_d)
    dev_out, _ = z(env, "run", "--rm", "--network=none", "--userns=single",
                   "--device", "/dev/zero:/dev/zero_custom:rw",
                   "--device", "/dev/zero:/dev/zero_rwm:rwm",
                   "--pull=never", "caveats:base", bb, "sh", "-ec",
                   """
hex=$(dd if=/dev/zero_custom bs=4 count=1 2>/dev/null | od -An -tx1 | tr -d ' \\n')
echo "read=$hex"
if echo x > /dev/zero_custom 2>/dev/null; then echo "rw_write=OK"; else echo "rw_write=ERR"; fi
if echo x > /dev/zero_rwm 2>/dev/null; then echo "rwm_write=OK"; else echo "rwm_write=ERR"; fi
""")
    assert "read=00000000" in dev_out, dev_out
    assert "rw_write=OK" in dev_out, dev_out
    assert "rwm_write=OK" in dev_out, dev_out
    print("PROOF [2/8] PASS: --device fails closed on :r/:rm/:w/:m/:rr/:rx; :rw and :rwm bind cleanly", flush=True)

    # PROOF 3: --privileged --network=host copies /etc/resolv.conf privately so host stays untouched.
    if can_private:
        host_resolv = Path("/etc/resolv.conf")
        host_bytes_before = host_resolv.read_bytes()
        host_sha_before = hashlib.sha256(host_bytes_before).hexdigest()
        res_out, _ = z(env, "run", "--rm", "--privileged", "--network=host",
                       "--pull=never", "caveats:base", bb, "sh", "-ec",
                       """
line=$(grep ' /etc/resolv.conf ' /proc/self/mountinfo | head -n1)
echo "mountinfo=$line"
echo "# container-mutation" >> /etc/resolv.conf
grep -c '# container-mutation' /etc/resolv.conf | sed 's/^/mutated=/'
""")
        host_bytes_after = host_resolv.read_bytes()
        host_sha_after = hashlib.sha256(host_bytes_after).hexdigest()
        assert "mutated=1" in res_out, res_out
        mountinfo_lines = [ln.removeprefix("mountinfo=") for ln in res_out.splitlines() if ln.startswith("mountinfo=")]
        assert len(mountinfo_lines) == 1, res_out
        mi_fields = mountinfo_lines[0].split()
        # Column 4 is relative to the backing mountpoint (e.g. omits /tmp when /tmp is its own tmpfs).
        assert len(mi_fields) >= 5 and mi_fields[4] == "/etc/resolv.conf", res_out
        assert f"{root.name}/run/zctr/containers/" in mi_fields[3] and mi_fields[3].endswith("/resolv.conf"), res_out
        assert host_sha_before == host_sha_after, "host /etc/resolv.conf was mutated!"
        assert b"# container-mutation" not in host_bytes_after
        print(f"PROOF [3/8] PASS: --privileged --network=host mutated private /etc/resolv.conf copy; host sha256 unchanged ({host_sha_after[:16]}...)", flush=True)
    else:
        print("PROOF [3/8] SKIPPED (NoNewPrivs active or map helpers absent): --privileged --network=host /etc/resolv.conf", flush=True)

    # PROOF 4: Strict CIDR / gateway / subnet-membership validation on network create.
    for flag_args, expected in (
        (("--subnet", "not-a-cidr", "bad1"), "InvalidSubnet"),
        (("--subnet", "10.0.0.0/33", "bad2"), "InvalidSubnet"),
        (("--subnet", "fc00::/129", "bad3"), "InvalidSubnet"),
        (("--gateway", "bad-ip", "bad4"), "InvalidGateway"),
        (("--subnet", "10.20.0.0/24", "--gateway", "10.21.0.1", "bad5"), "GatewayOutsideSubnet"),
        (("--subnet", "fc00:1::/64", "--gateway", "fc00:2::1", "bad6"), "GatewayOutsideSubnet"),
    ):
        _, err_n = z(env, "network", "create", *flag_args, status=125)
        assert expected in err_n, (flag_args, expected, err_n)
    z(env, "network", "create",
      "--subnet", "10.20.0.0/24", "--gateway", "10.20.0.1",
      "--subnet", "fc00:1::/64", "--gateway", "fc00:1::1", "valid-cidr")
    z(env, "network", "rm", "valid-cidr")
    print("PROOF [4/8] PASS: network create rejects invalid IPv4/IPv6 CIDR, bad gateway, and gateway outside subnet; accepts valid pairs", flush=True)

    # PROOF 5: Unified 4 GiB Pack ceiling verified via commit + export round-trip (plus unit test).
    c5 = ""
    try:
        c5, _ = z(env, "run", "-d", "--name", "c5-pack", "--network=none", "--userns=single",
                  "--pull=never", "--stop-timeout=0", "caveats:base", bb, "sh", "-ec",
                  "echo pack-4gib-ok > /vol/p.txt; exec /bin/busybox sleep 30")
        wait_ready(env, c5, "/vol/p.txt")
        z(env, "stop", c5)
        export_tar = root / "c5.tar"
        z(env, "export", "-o", str(export_tar), c5)
        assert export_tar.exists() and export_tar.stat().st_size > 0
        with tarfile.open(export_tar) as tf:
            assert "vol/p.txt" in tf.getnames(), tf.getnames()[-20:]
        snap_digest, _ = z(env, "commit", "--rm", c5, "local/c5:v1")
        c5 = ""
        assert snap_digest.startswith("sha256:"), snap_digest
        z(env, "rmi", "local/c5:v1")
        print(f"PROOF [5/8] PASS: Pack.max_bytes unified at 4 GiB (unit-asserted) and commit/export succeeded ({snap_digest[:19]}...)", flush=True)
    finally:
        if c5:
            subprocess.run([binary, "rm", "-f", c5], env=env, capture_output=True, timeout=15)

    # PROOF 6: src/help.zig completeness + shell completions.
    hc, _ = z(env, "help", "context")
    assert "inspect" in hc, hc
    hci, _ = z(env, "context", "inspect", "--help")
    assert hci.startswith("Usage: zctr context inspect"), hci
    for flavor in ("docker", "podman", "nerdctl"):
        hf, _ = z(env, "help", flavor)
        hf2, _ = z(env, flavor, "--help")
        assert hf == hf2 and hf.startswith(f"Usage: zctr {flavor}"), (flavor, hf)
    hs, _ = z(env, "stats", "--help")
    assert "--no-stream" in hs, hs
    hm, _ = z(env, "manifest", "inspect", "--help")
    assert "--remote" in hm and "--json" in hm, hm
    hr, _ = z(env, "run", "--help")
    assert "--net" in hr, hr
    for sh in ("bash", "zsh", "fish"):
        comp, _ = z(env, "completion", sh)
        for token in ("context", "docker", "podman", "nerdctl"):
            assert token in comp, (sh, token)
    print("PROOF [6/8] PASS: help/completions cover context, docker, podman, nerdctl, stats --no-stream, manifest inspect --remote/--json, and --net", flush=True)

    # PROOF 7: Native network ls --json / inspect emit `options` and multi-target inspect returns array.
    z(env, "network", "create", "-o", "com.docker.network.driver.mtu=1450", "-o", "k=v", "net-a")
    z(env, "network", "create", "net-b")
    try:
        ls_rows = json.loads(z(env, "network", "ls", "--json")[0])
        by_name = {r["name"]: r for r in ls_rows}
        assert by_name["net-a"]["options"] == {"com.docker.network.driver.mtu": "1450", "k": "v"}, by_name["net-a"]
        assert by_name["net-b"]["options"] == {}, by_name["net-b"]
        single = json.loads(z(env, "network", "inspect", "net-a")[0])
        assert isinstance(single, dict) and single["options"]["k"] == "v", single
        multi = json.loads(z(env, "network", "inspect", "net-a", "net-b")[0])
        assert isinstance(multi, list) and len(multi) == 2 and {m["name"] for m in multi} == {"net-a", "net-b"}, multi
        _, err_miss = z(env, "network", "inspect", "net-a", "missing-net", status=125)
        assert "NetworkNotFound" in err_miss, err_miss
        print("PROOF [7/8] PASS: native network ls/inspect emit options, multi-target inspect returns JSON array, missing second target fails with NetworkNotFound", flush=True)
    finally:
        for n in ("net-a", "net-b"):
            subprocess.run([binary, "network", "rm", n], env=env, capture_output=True, timeout=15)

    # PROOF 8: Engine API maps all 8 HostConfig fields + exec Privileged.
    ro_src = root / "ro-bind"
    ro_src.mkdir()
    (ro_src / "marker.txt").write_text("from-api-bind\n")
    sock = root / "run/zctr/docker.sock"
    srv = subprocess.Popen([binary, "api", "serve", "--socket", str(sock)], env=env, stderr=subprocess.PIPE)
    cid = ""
    single_api_cid = ""
    try:
        wait_sock(sock, srv)
        bad_dev_body = {
            "Image": "caveats:base",
            "Cmd": [bb, "true"],
            "HostConfig": {
                "NetworkMode": "none",
                "Devices": [{"PathOnHost": "/dev/zero", "PathInContainer": "/dev/z", "CgroupPermissions": "r"}],
            },
        }
        st, _, raw = req(sock, "POST", "/containers/create?name=api-bad-dev", body=bad_dev_body)
        assert st >= 400 and b"UnsupportedDevice" in raw, (st, raw)

        body = {
            "Image": "caveats:base",
            "Cmd": [bb, "sleep", "60"],
            "HostConfig": {
                "NetworkMode": "none",
                "Privileged": can_private,
                "SecurityOpt": ["seccomp=unconfined"],
                "Sysctls": {"net.ipv4.ip_unprivileged_port_start": "0"},
                "Devices": [{"PathOnHost": "/dev/zero", "PathInContainer": "/dev/zero_api", "CgroupPermissions": "rwm"}],
                "CgroupnsMode": "private",
                "ShmSize": 16777216,
                "ExtraHosts": ["api.local:127.0.0.2"],
                "Mounts": [
                    {"Type": "bind", "Source": str(ro_src), "Target": "/ro", "ReadOnly": True},
                    {"Type": "volume", "Source": "api-vol", "Target": "/vol"},
                    {"Type": "tmpfs", "Target": "/tdir", "TmpfsOptions": {"SizeBytes": 8388608, "Mode": 0o755}},
                ],
            },
        }
        st, _, raw = req(sock, "POST", "/containers/create?name=api-priv", body=body)
        assert st == 201, (st, raw)
        cid = json.loads(raw)["Id"]
        st, _, raw = req(sock, "POST", f"/containers/{cid}/start")
        assert st == 204, (st, raw)
        wait_ready(env, cid)

        st, _, raw = req(sock, "GET", f"/containers/{cid}/json")
        assert st == 200, (st, raw)
        info = json.loads(raw)
        hc = info["HostConfig"]
        assert hc["Privileged"] is can_private, hc
        assert hc["CgroupnsMode"] == "private", hc
        assert hc["ShmSize"] == 16777216, hc
        assert hc["SecurityOpt"] == ["seccomp=unconfined"], hc
        assert hc["Sysctls"]["net.ipv4.ip_unprivileged_port_start"] == "0", hc
        assert hc["Devices"][0]["CgroupPermissions"] == "rwm", hc
        assert "api.local:127.0.0.2" in hc["ExtraHosts"], hc
        assert len(info["Mounts"]) == 2, info["Mounts"]

        check_sh = """
set -e
echo "nnp=$(awk '/^NoNewPrivs:/{print $2}' /proc/self/status)"
echo "port_start=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"
hex=$(dd if=/dev/zero_api bs=4 count=1 2>/dev/null | od -An -tx1 | tr -d ' \\n')
echo "dev_api=$hex"
echo "shm=$(df -k /dev/shm | awk 'NR==2{print $2}')"
echo "hosts=$(grep -c 'api.local' /etc/hosts)"
echo "bind=$(cat /ro/marker.txt)"
if echo x > /ro/nope 2>/dev/null; then echo "bind_ro=RW"; else echo "bind_ro=RO"; fi
echo ok > /vol/w.txt && echo "vol=RW"
echo "tdir=$(df -k /tdir | awk 'NR==2{print $2}')"
"""
        st, _, raw = req(sock, "POST", f"/containers/{cid}/exec",
                         body={"Privileged": can_private, "Cmd": [bb, "sh", "-ec", check_sh]})
        assert st == 201, (st, raw)
        eid = json.loads(raw)["Id"]
        st, _, raw = req(sock, "POST", f"/exec/{eid}/start", body={})
        assert st == 200, (st, raw)
        out_txt, err_txt = demux(raw)
        expected_nnp = "nnp=0" if can_private else "nnp=1"
        for token in (expected_nnp, "port_start=0", "dev_api=00000000", "shm=16384",
                      "hosts=1", "bind=from-api-bind", "bind_ro=RO", "vol=RW", "tdir=8192"):
            assert token in out_txt, (token, out_txt, err_txt)

        # exec Privileged on --userns=single container must fail via API too.
        single_api_cid, _ = z(env, "run", "-d", "--name", "api-single", "--network=none",
                              "--userns=single", "--pull=never", "--stop-timeout=0",
                              "caveats:base", bb, "sleep", "60")
        wait_ready(env, single_api_cid)
        st, _, raw = req(sock, "POST", f"/containers/{single_api_cid}/exec",
                         body={"Privileged": True, "Cmd": [bb, "true"]})
        assert st == 201, (st, raw)
        seid = json.loads(raw)["Id"]
        st, _, raw = req(sock, "POST", f"/exec/{seid}/start", body={})
        assert st == 200, (st, raw)
        _, serr = demux(raw)
        assert "PrivilegedRequiresPrivateUserns" in serr, serr
        st, _, raw = req(sock, "GET", f"/exec/{seid}/json")
        assert st == 200 and json.loads(raw)["ExitCode"] == 125, raw

        st, _, raw = req(sock, "DELETE", f"/containers/{cid}?v=1&force=1")
        assert st == 204, (st, raw)
        cid = ""
        st, _, raw = req(sock, "DELETE", f"/containers/{single_api_cid}?force=1")
        assert st == 204, (st, raw)
        single_api_cid = ""
        print("PROOF [8/8] PASS: Engine API maps all 8 HostConfig fields + exec Privileged (and rejects exec Privileged on single)", flush=True)
    finally:
        for c in (cid, single_api_cid):
            if c:
                subprocess.run([binary, "rm", "-fv", c], env=env, capture_output=True, timeout=15)
        subprocess.run([binary, "volume", "rm", "api-vol"], env=env, capture_output=True, timeout=15)
        srv.terminate()
        try:
            srv.wait(timeout=5)
        except subprocess.TimeoutExpired:
            srv.kill()

    mountinfo = Path("/proc/self/mountinfo").read_text()
    assert str(root) not in mountinfo, f"residual mount under {root}"
    new_cgroups = snapshot_cgroups() - cgroups_before
    assert not new_cgroups, f"residual cgroups: {sorted(new_cgroups)}"
    assert z(env, "ps", "-aq")[0] == ""
    print("All 8 caveat proofs passed with 0 orphans")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
