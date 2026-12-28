"""Deterministic HTTP faults against a loopback OCI endpoint."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading

engine = str(Path(sys.argv[1]).resolve())
data = io.BytesIO()
with tarfile.open(mode="w", fileobj=data) as tar:
    body = Path(shutil.which("busybox")).read_bytes()
    header = tarfile.TarInfo("bin/busybox")
    header.size = len(body)
    header.mode = 0o755
    tar.addfile(header, io.BytesIO(body))
layer = data.getvalue()
objects = {}


def descriptor(kind, blob):
    digest = "sha256:" + hashlib.sha256(blob).hexdigest()
    objects[digest] = blob
    return {"mediaType": "application/vnd.oci.image." + kind, "size": len(blob), "digest": digest}


native = dict(x86_64="amd64", aarch64="arm64", riscv64="riscv64")[platform.machine()]
desc = descriptor("layer.v1.tar", layer)
cfg = json.dumps({"os": "linux", "architecture": native, "config": {"Cmd": ["/bin/busybox", "true"]},
                  "rootfs": {"type": "layers", "diff_ids": [desc["digest"]]}}).encode()
manifest = json.dumps({"schemaVersion": 2, "config": descriptor("config.v1+json", cfg), "layers": [desc]}).encode()
objects["latest"] = manifest
secret = "temporary-helper-test"
basic = "Basic " + base64.b64encode(("synthetic:" + secret).encode()).decode()


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, body=b"", headers=None, interrupt=False):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body[:196608] if interrupt else body)
        self.close_connection = True

    def do_GET(self):
        auth = self.headers.get("Authorization")
        if self.path.startswith("/token?"):
            if auth != basic:
                return self.reply(403)
            self.server.issued += 1
            self.server.token = "token-" + str(self.server.issued)
            return self.reply(200, json.dumps({"token": self.server.token}).encode())
        if not self.server.token or auth != "Bearer " + self.server.token:
            return self.reply(401, headers={"WWW-Authenticate": f'Bearer realm="http://{host}/token",service="test"'})
        self.server.token = None  # A one-use token forces renewal on each request.
        if self.path == "/v2/":
            return self.reply(200, b"{}")
        key = self.path.rsplit("/", 1)[1]
        if key not in objects:
            return self.reply(404)
        if key != desc["digest"]:
            return self.reply(200, objects[key])
        raw = self.headers.get("Range")
        if not raw:
            return self.reply(200, layer, interrupt=True)
        start = int(raw.removeprefix("bytes=").removesuffix("-"))
        self.server.offset = start
        value = f"bytes {start}-{len(layer)-1}/{len(layer)}"
        return self.reply(206, layer[start:], {"Content-Range": value})


def run(*args, code=0, stdin=None):
    r = subprocess.run([engine, *args], capture_output=True, text=True, timeout=20, input=stdin)
    assert secret not in r.stderr + r.stdout and basic not in r.stderr + r.stdout
    assert r.returncode == code, (args[0], r.returncode, r.stderr[-512:])
    return r.stdout.strip()


def verify(temp, server):
    for k, part in (("CONFIG_HOME", "config"), ("RUNTIME_DIR", "runtime"),
                    ("CACHE_HOME", "cache"), ("DATA_HOME", "data")):
        os.environ["XDG_" + k] = str(temp / part)
    config = temp / "config/zctr"
    config.mkdir(mode=0o700, parents=True)
    registry = config / "registries.json"
    registry.write_text(json.dumps([dict(host=host, http=True, helper="fixture")]))
    helper = temp / "docker-credential-fixture"
    helper.write_text("""#!/usr/bin/env python3
import sys, json, pathlib
path = pathlib.Path(__file__).with_name('test-credentials')
op, = sys.argv[1:]
data = sys.stdin.read()
if op == 'store':
    record = json.loads(data)
    assert record["ServerURL"].startswith("http://127.0.0.1:")
    path.write_text(data)
elif op in ('get', 'erase'):
    value = json.loads(path.read_text())
    assert data == value.pop('ServerURL')
    if op == 'get':
        print(json.dumps(value))
    else:
        path.unlink()
else:
    sys.exit(1)
""")
    helper.chmod(0o700)
    os.environ["PATH"] = str(temp) + ":" + os.environ["PATH"]
    run("login", "-u", "synthetic", "--password-stdin", host, stdin=secret + "\n")
    assert not list(config.glob("auth-*"))
    name = host + "/sample"
    run("pull", name, code=125)
    assert name not in run("images")
    part, = (temp / "cache/zctr/blobs/sha256").glob("*.part")
    length = part.stat().st_size
    assert 0 < length < len(layer) and part.read_bytes() == layer[:length]
    run("pull", name)
    assert server.offset == length and server.issued >= 5
    assert not part.exists()
    run("run", "--rm", "--pull=never", "--network=none", name)
    run("logout", host)
    assert not (temp / "test-credentials").exists()
    print(f"Credential protocol, {server.issued} token grants, {length} resumed bytes and digest verification passed")


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
    host = "127.0.0.1:" + str(server.server_port)
    server.issued = server.offset = 0
    server.token = None
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    try:
        verify(Path(tmp), server)
    finally:
        server.shutdown()
        worker.join()
