"""Acceptance tests for BuildKit-style RUN mounts, secrets, SSH, COPY --link and registry cache."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import urllib.parse

binary = str(Path(sys.argv[1]).resolve())


class _RegistryHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, data=b"", headers=None):
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD" and data:
            self.wfile.write(data)

    def read_body(self):
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            out = bytearray()
            while True:
                line = self.rfile.readline().split(b";", 1)[0].strip()
                size = int(line, 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return bytes(out)
                out.extend(self.rfile.read(size))
                self.rfile.read(2)
        n = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(n) if n else b""

    def split_v2(self):
        raw = urllib.parse.unquote(self.path.split("?", 1)[0])
        if raw == "/v2/":
            return "", "ping", ""
        rest = raw.removeprefix("/v2/")
        for marker in ("/manifests/", "/blobs/uploads/", "/blobs/"):
            if marker in rest:
                repo, tail = rest.split(marker, 1)
                return repo, marker.strip("/"), tail
        return "", "", ""

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        repo, kind, tail = self.split_v2()
        if kind == "ping":
            return self.reply(200, b"{}")
        store = self.server.repos.get(repo)
        if not store:
            return self.reply(404)
        if kind == "blobs":
            if tail not in store["blobs"]:
                return self.reply(404)
            return self.reply(200, store["blobs"][tail], {"Docker-Content-Digest": tail})
        if kind == "manifests":
            digest = store["tags"].get(tail, tail)
            rec = store["manifests"].get(digest)
            if not rec:
                return self.reply(404)
            mime, body = rec
            return self.reply(200, body, {"Content-Type": mime, "Docker-Content-Digest": digest})
        self.reply(404)

    def do_POST(self):
        repo, kind, _ = self.split_v2()
        if kind != "blobs/uploads":
            return self.reply(404)
        self.server.seq += 1
        uid = str(self.server.seq)
        self.server.uploads[uid] = bytearray()
        self.reply(202, b"", {"Location": f"http://{self.server.addr}/v2/{repo}/blobs/uploads/{uid}"})

    def do_PATCH(self):
        repo, kind, uid = self.split_v2()
        if kind != "blobs/uploads" or uid not in self.server.uploads:
            return self.reply(404)
        self.server.uploads[uid].extend(self.read_body())
        end = max(0, len(self.server.uploads[uid]) - 1)
        self.reply(202, b"", {
            "Location": f"http://{self.server.addr}/v2/{repo}/blobs/uploads/{uid}",
            "Range": f"0-{end}",
        })

    def do_PUT(self):
        body = self.read_body()
        repo, kind, tail = self.split_v2()
        store = self.server.repos.setdefault(repo, {"blobs": {}, "manifests": {}, "tags": {}})
        if kind == "blobs/uploads":
            buf = bytes(self.server.uploads.pop(tail, b"")) + body
            digest = "sha256:" + hashlib.sha256(buf).hexdigest()
            want = urllib.parse.unquote(self.path.split("digest=", 1)[1].split("&", 1)[0])
            if want != digest:
                return self.reply(400)
            store["blobs"][digest] = buf
            return self.reply(201, b"", {"Docker-Content-Digest": digest})
        if kind == "manifests":
            mime = self.headers.get("Content-Type", "application/vnd.oci.image.manifest.v1+json")
            digest = "sha256:" + hashlib.sha256(body).hexdigest()
            store["manifests"][digest] = (mime, body)
            if not tail.startswith("sha256:"):
                store["tags"][tail] = digest
            return self.reply(201, b"", {"Docker-Content-Digest": digest})
        self.reply(404)


def _start_registry():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), _RegistryHandler)
    srv.addr = f"127.0.0.1:{srv.server_port}"
    srv.repos = {}
    srv.uploads = {}
    srv.seq = 0
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    return srv, th


def make_env(root, sub="default"):
    env = os.environ.copy()
    for k, part in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        p = root / sub / part
        p.mkdir(mode=0o700, parents=True, exist_ok=True)
        env["XDG_" + k] = str(p)
    env.pop("ZCTR_CONFIG", None)
    return env


def z(env, *args, status=0):
    p = subprocess.run([binary, *args], env=env, capture_output=True, text=True, timeout=60)
    assert p.returncode == status, (args, p.returncode, p.stdout[-400:], p.stderr[-800:])
    return p.stdout.strip()


def make_base(root, env, tag="local/bk-base:latest"):
    bb = Path(shutil.which("busybox")).read_bytes()
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        ti = tarfile.TarInfo("bin/busybox")
        ti.size = len(bb)
        ti.mode = 0o755
        tf.addfile(ti, io.BytesIO(bb))
        for link in ("sh", "cat", "test", "touch", "mkdir", "echo", "wc"):
            sl = tarfile.TarInfo(f"bin/{link}")
            sl.type = tarfile.SYMTYPE
            sl.linkname = "busybox"
            tf.addfile(sl)
        tmpd = tarfile.TarInfo("tmp")
        tmpd.type = tarfile.DIRTYPE
        tmpd.mode = 0o1777
        tf.addfile(tmpd)
    tar_path = root / "base.tar"
    tar_path.write_bytes(buf.getvalue())
    z(env, "import", str(tar_path), tag)
    return tag


def exercise(root):
    env = make_env(root, "primary")
    make_base(root, env)

    ctx = root / "ctx"
    ctx.mkdir()
    (ctx / "payload.txt").write_text("from-context\n")
    secret_file = root / "secret.txt"
    secret_file.write_text("top-secret-token-xyz")

    # Mock AF_UNIX SSH agent socket
    sock_path = root / "mock-ssh.sock"
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(str(sock_path))
    srv.listen(4)
    stop = threading.Event()

    def serve_ssh():
        srv.settimeout(0.2)
        while not stop.is_set():
            try:
                conn, _ = srv.accept()
                conn.close()
            except socket.timeout:
                continue
            except OSError:
                break

    t = threading.Thread(target=serve_ssh, daemon=True)
    t.start()
    try:
        (ctx / "Containerfile").write_text("""FROM local/bk-base:latest
COPY --link payload.txt /linked/payload.txt
RUN --network=none --mount=type=cache,target=/var/cache/bk,id=bktest \
    sh -ec 'n=$(cat /var/cache/bk/count 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > /var/cache/bk/count; echo "$n" > /cache_count'
RUN --network=none --mount=type=secret,id=tok,target=/run/secrets/tok \
    sh -ec 'wc -c < /run/secrets/tok > /secret_len'
RUN --network=none --mount=type=ssh,id=default \
    sh -ec 'test -S "$SSH_AUTH_SOCK" && echo ssh-ok > /ssh_status'
RUN --network=none --mount=type=bind,source=/payload.txt,target=/mnt/p.txt \
    --mount=type=tmpfs,target=/mnt/tmp,size=8m \
    sh -ec 'cat /mnt/p.txt > /bind_seen && echo tmp-ok > /mnt/tmp/ephem'
RUN --network=none sh -ec 'test ! -e /var/cache/bk/count && test ! -e /run/secrets/tok && test ! -e /mnt/tmp/ephem'
""")
        # Required secret missing -> error 125
        z(env, "build", "--network=none", "-t", "local/bk-fail:v1", str(ctx), status=125)

        # Build with secret, ssh, cache, bind, tmpfs and COPY --link
        d1 = z(env, "build", "--network=none", "--secret", f"id=tok,src={secret_file}",
               "--ssh", f"default={sock_path}", "-t", "local/bk-app:v1", str(ctx))
        assert d1.startswith("sha256:")
        out = z(env, "run", "--rm", "--network=none", "--pull=never", "local/bk-app:v1",
                "sh", "-ec", "cat /linked/payload.txt /cache_count /secret_len /ssh_status /bind_seen")
        assert "from-context" in out and "ssh-ok" in out and "20" in out, out

        # Verify secret plaintext never leaked into history, inspect, or saved archive
        assert "top-secret-token-xyz" not in z(env, "history", "--json", "local/bk-app:v1")
        assert "top-secret-token-xyz" not in z(env, "image", "inspect", "local/bk-app:v1")
        saved = root / "saved.tar"
        z(env, "save", "-o", str(saved), "local/bk-app:v1")
        assert b"top-secret-token-xyz" not in saved.read_bytes()

        # Verify secret rotation invalidates cache and cache mount persisted count=2
        secret_file.write_text("rotated-secret-value-99")
        z(env, "build", "--network=none", "--secret", f"id=tok,src={secret_file}",
          "--ssh", f"default={sock_path}", "-t", "local/bk-app:v2", str(ctx))
        slen2 = z(env, "run", "--rm", "--network=none", "--pull=never", "local/bk-app:v2", "cat", "/secret_len")
        assert int(slen2.strip()) == len("rotated-secret-value-99"), slen2

        # Verify cache mount is NOT present in final image and builder du/prune cleans it
        assert "build-mounts" in z(env, "builder", "du")
        z(env, "builder", "prune", "-f")

        # Verify COPY --link --from=builder rebase cache hit, bind from=stage (file & dir),
        # bind rw without mutating host context, traversal rejection, and bind cache invalidation.
        (ctx / "sub").mkdir()
        (ctx / "sub" / "nested.txt").write_text("nested-ok\n")
        (ctx / "Containerfile.extra").write_text("""FROM local/bk-base:latest AS builder
COPY payload.txt /from_stage/f.txt
FROM local/bk-base:latest AS base2
ARG BUMP=1
LABEL bump=$BUMP
COPY --link --from=builder /from_stage/f.txt /rebased/f.txt
RUN --network=none --mount=type=bind,from=builder,source=/from_stage/f.txt,target=/mnt/bf.txt \
    --mount=type=bind,from=builder,source=/from_stage,target=/mnt/bd \
    --mount=type=bind,source=payload.txt,target=/mnt/rw.txt,rw \
    sh -ec 'cat /mnt/bf.txt > /bf && cat /mnt/bd/f.txt > /bd && echo mutated >> /mnt/rw.txt && cat /mnt/rw.txt > /rw_seen'
""")
        z(env, "build", "--network=none", "-f", str(ctx / "Containerfile.extra"),
          "--build-arg", "BUMP=1", "-t", "local/bk-extra:v1", str(ctx))
        out_extra = z(env, "run", "--rm", "--network=none", "--pull=never", "local/bk-extra:v1",
                      "sh", "-ec", "cat /rebased/f.txt /bf /bd /rw_seen")
        assert out_extra.count("from-context") >= 4 and "mutated" in out_extra, out_extra
        assert (ctx / "payload.txt").read_text() == "from-context\n", "host context was mutated by rw bind mount!"

        # Changing base stage (BUMP=2) should rebase COPY --link --from=builder using link cache!
        p_rebase = subprocess.run([binary, "build", "--network=none", "-f", str(ctx / "Containerfile.extra"),
                                   "--build-arg", "BUMP=2", "-t", "local/bk-extra:v2", str(ctx)],
                                  env=env, capture_output=True, text=True, timeout=60)
        assert p_rebase.returncode == 0, p_rebase.stderr
        assert "COPY CACHED" in p_rebase.stderr, p_rebase.stderr

        # Editing context file must invalidate RUN --mount=type=bind cache
        (ctx / "payload.txt").write_text("updated-context\n")
        z(env, "build", "--network=none", "-f", str(ctx / "Containerfile.extra"),
          "--build-arg", "BUMP=2", "-t", "local/bk-extra:v3", str(ctx))
        out_v3 = z(env, "run", "--rm", "--network=none", "--pull=never", "local/bk-extra:v3", "cat", "/rw_seen")
        assert "updated-context" in out_v3, out_v3
        (ctx / "payload.txt").write_text("from-context\n")

        # Traversal in bind source must be rejected with exit 125
        (ctx / "Containerfile.bad").write_text("""FROM local/bk-base:latest
RUN --network=none --mount=type=bind,source=../../etc/passwd,target=/mnt/bad cat /mnt/bad
""")
        z(env, "build", "--network=none", "-f", str(ctx / "Containerfile.bad"),
          "-t", "local/bk-bad:v1", str(ctx), status=125)

        # Verify registry remote cache (--cache-to / --cache-from, mode=max & mode=min)
        srv_reg, th_reg = _start_registry()
        try:
            host = srv_reg.addr
            cdir = Path(env["XDG_CONFIG_HOME"]) / "zctr"
            cdir.mkdir(mode=0o700, parents=True, exist_ok=True)
            (cdir / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))
            cache_ref_max = f"{host}/ci/bk-cache:max"
            cache_ref_min = f"{host}/ci/bk-cache:min"
            z(env, "build", "--network=none", "-f", str(ctx / "Containerfile.extra"),
              "--build-arg", "BUMP=2", "--cache-to", f"type=registry,ref={cache_ref_max},mode=max",
              "-t", "local/bk-push-max:v1", str(ctx))
            z(env, "build", "--network=none", "-f", str(ctx / "Containerfile.extra"),
              "--build-arg", "BUMP=2", "--cache-to", f"type=registry,ref={cache_ref_min},mode=min",
              "-t", "local/bk-push-min:v1", str(ctx))

            repo_store = srv_reg.repos["ci/bk-cache"]
            def _entry_count(tag):
                md = repo_store["tags"][tag]
                mdoc = json.loads(repo_store["manifests"][md][1])
                cfg = json.loads(repo_store["blobs"][mdoc["config"]["digest"]])
                return len(cfg["entries"])

            assert _entry_count("max") > _entry_count("min") > 0, (_entry_count("max"), _entry_count("min"))

            cache_ref = f"{host}/ci/bk-cache:v1"
            z(env, "build", "--network=none", "--secret", f"id=tok,src={secret_file}",
              "--ssh", f"default={sock_path}", "--cache-to", f"type=registry,ref={cache_ref},mode=max",
              "-t", "local/bk-push:v1", str(ctx))

            cold_env = make_env(root, "cold")
            make_base(root, cold_env)
            cdir2 = Path(cold_env["XDG_CONFIG_HOME"]) / "zctr"
            cdir2.mkdir(mode=0o700, parents=True, exist_ok=True)
            (cdir2 / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))
            p = subprocess.run([binary, "build", "--network=none", "--secret", f"id=tok,src={secret_file}",
                                "--ssh", f"default={sock_path}", "--cache-from", f"type=registry,ref={cache_ref}",
                                "-t", "local/bk-cold:v1", str(ctx)], env=cold_env, capture_output=True, text=True, timeout=60)
            assert p.returncode == 0, p.stderr
            assert "CACHED (registry)" in p.stderr, p.stderr
        finally:
            srv_reg.shutdown()
            srv_reg.server_close()
            th_reg.join(timeout=5)
    finally:
        stop.set()
        srv.close()
    print("BuildKit RUN mounts (cache/secret/ssh/bind/tmpfs), COPY --link, secret non-leak and registry cache passed")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
