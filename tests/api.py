"""Acceptance tests for the on-demand Docker Engine Unix socket API (`zctr api serve`)."""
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
import urllib.parse

binary = str(Path(sys.argv[1]).resolve())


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


def tar_bytes(files):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        for name, content, mode in files:
            info = tarfile.TarInfo(name)
            info.size = len(content)
            info.mode = mode
            tf.addfile(info, io.BytesIO(content))
    return buf.getvalue()


def wait_sock(path, proc):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise AssertionError(f"api serve exited early: {proc.stderr.read().decode()}")
        if path.exists():
            return
        time.sleep(0.02)
    raise AssertionError("socket did not appear")


def exercise(root):
    env = os.environ.copy()
    for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        p = root / sub
        p.mkdir(mode=0o700, parents=True, exist_ok=True)
        env["XDG_" + k] = str(p)
    env.pop("ZCTR_CONFIG", None)

    bb = Path(shutil.which("busybox")).read_bytes()
    base_tar = root / "base.tar"
    base_tar.write_bytes(tar_bytes([("bin/busybox", bb, 0o755)]))
    subprocess.run([binary, "import", str(base_tar), "local/api-base:latest"], env=env, check=True, stdout=subprocess.DEVNULL)

    units = subprocess.check_output([binary, "generate", "systemd-socket"], env=env, text=True)
    assert "[Socket]" in units and "ListenStream=" in units and "Delegate=yes" in units

    # Test idle-timeout auto-exit
    idle_sock = root / "run/zctr/idle.sock"
    idle_proc = subprocess.Popen([binary, "api", "serve", "--socket", str(idle_sock), "--idle-timeout=300ms"],
                                 env=env, stderr=subprocess.PIPE)
    assert idle_proc.wait(timeout=5) == 0
    assert not idle_sock.exists()

    sock = root / "run/zctr/docker.sock"
    srv = subprocess.Popen([binary, "api", "serve", "--socket", str(sock)], env=env, stderr=subprocess.PIPE)
    try:
        wait_sock(sock, srv)
        assert (sock.stat().st_mode & 0o777) == 0o600

        st, hdrs, body = req(sock, "GET", "/_ping")
        assert st == 200 and body == b"OK" and hdrs["api-version"] == "1.47"
        st, _, body = req(sock, "GET", "/v1.45/version")
        assert st == 200 and json.loads(body)["ApiVersion"] == "1.47"
        st, _, body = req(sock, "GET", "/info")
        assert st == 200 and json.loads(body)["Driver"] == "overlayfs"

        # Build via POST /build with tar context
        ctx = tar_bytes([
            ("Containerfile", b"FROM local/api-base:latest\nLABEL org.example=api\nWORKDIR /app\nCMD [\"/bin/busybox\",\"sh\",\"-c\",\"echo ready; echo warn >&2; sleep 30\"]\n", 0o644),
        ])
        st, _, body = req(sock, "POST", "/build?t=local/api-built:v1", body=ctx, headers={"Content-Type": "application/x-tar"})
        assert st == 200 and b"sha256:" in body, (st, body)

        # Create & start container with labels and Testcontainers-style dynamic port
        create_body = {
            "Image": "local/api-built:v1",
            "Labels": {"org.testcontainers": "true", "suite": "api"},
            "HostConfig": {
                "NetworkMode": "pasta",
                "PortBindings": {"8080/tcp": [{"HostIp": "127.0.0.1", "HostPort": ""}]},
            },
        }
        st, _, body = req(sock, "POST", "/v1.45/containers/create?name=tc-api", body=create_body)
        assert st == 201, (st, body)
        cid = json.loads(body)["Id"]
        st, _, _ = req(sock, "POST", f"/containers/{cid}/start")
        assert st == 204
        st, _, body = req(sock, "GET", f"/containers/{cid}/json")
        assert st == 200
        info = json.loads(body)
        assert info["State"]["Running"] and info["Config"]["Labels"]["org.testcontainers"] == "true"
        bound = info["NetworkSettings"]["Ports"]["8080/tcp"][0]["HostPort"]
        assert int(bound) > 0

        # Filter by label
        flt = urllib.parse.quote(json.dumps({"label": ["org.testcontainers=true"]}))
        st, _, body = req(sock, "GET", f"/containers/json?all=1&filters={flt}")
        assert st == 200
        ids = [c["Id"] for c in json.loads(body)]
        assert cid in ids, ids

        # Logs demux
        time.sleep(0.25)
        st, hdrs, body = req(sock, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1")
        assert st == 200 and "multiplexed" in hdrs["content-type"]
        out_txt, err_txt = demux(body)
        assert "ready" in out_txt and "warn" in err_txt, (out_txt, err_txt)

        # Exec create + start + inspect
        st, _, body = req(sock, "POST", f"/containers/{cid}/exec", body={"Cmd": ["/bin/busybox", "echo", "exec-ok"]})
        assert st == 201
        eid = json.loads(body)["Id"]
        st, _, body = req(sock, "POST", f"/exec/{eid}/start", body={})
        assert st == 200
        eout, _ = demux(body)
        assert "exec-ok" in eout, eout
        st, _, body = req(sock, "GET", f"/exec/{eid}/json")
        assert st == 200 and json.loads(body)["ExitCode"] == 0

        # Archive put + get
        payload = tar_bytes([("hello.txt", b"via-api-archive\n", 0o644)])
        st, _, body = req(sock, "PUT", f"/containers/{cid}/archive?path=/app", body=payload, headers={"Content-Type": "application/x-tar"})
        assert st == 200, (st, body)
        st, _, body = req(sock, "GET", f"/containers/{cid}/archive?path=/app/hello.txt")
        assert st == 200 and b"via-api-archive" in body, (st, body)

        # Volume & network CRUD
        st, _, body = req(sock, "POST", "/volumes/create", body={"Name": "api-vol"})
        assert st == 201
        st, _, body = req(sock, "GET", "/volumes")
        assert st == 200 and any(v["Name"] == "api-vol" for v in json.loads(body)["Volumes"])
        st, _, _ = req(sock, "DELETE", "/volumes/api-vol")
        assert st == 204
        st, _, body = req(sock, "POST", "/networks/create", body={"Name": "api-net", "Internal": True})
        assert st == 201
        st, _, _ = req(sock, "DELETE", "/networks/api-net")
        assert st == 204

        # Stop & delete
        st, _, _ = req(sock, "POST", f"/containers/{cid}/stop?t=0")
        assert st == 204
        st, _, _ = req(sock, "DELETE", f"/containers/{cid}?force=1")
        assert st == 204

        # Label CLI filter test + create --rm
        cli_cid = subprocess.check_output(
            [binary, "create", "--rm", "--network=none", "--pull=never", "-l", "role=worker", "local/api-built:v1", "/bin/busybox", "true"],
            env=env, text=True,
        ).strip()
        assert subprocess.check_output([binary, "ps", "-aq", "--filter=label=role=worker"], env=env, text=True).strip() == cli_cid
        subprocess.run([binary, "start", "-a", cli_cid], env=env, check=True)
        assert cli_cid not in subprocess.check_output([binary, "ps", "-aq"], env=env, text=True)

        # Exercise real docker CLI against zctr api serve when installed
        if shutil.which("docker"):
            dh = f"unix://{sock}"
            dv = subprocess.check_output(["docker", "-H", dh, "version", "--format", "{{.Server.APIVersion}}"], text=True, timeout=15).strip()
            assert dv == "1.47", dv
            di = subprocess.check_output(["docker", "-H", dh, "info", "--format", "{{.Driver}}"], text=True, timeout=15).strip()
            assert di == "overlayfs", di
    finally:
        srv.terminate()
        srv.wait(timeout=5)
    assert not sock.exists()
    print("Docker Engine API, labels, create --rm, exec, logs, archive, build, volume/network and idle timeout passed")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
