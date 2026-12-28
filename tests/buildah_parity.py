"""Buildah 1.33.7 functional parity, multi-platform manifests and failure cleanup."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

binary = str(Path(sys.argv[1]).resolve())
busybox = Path(shutil.which("busybox"))


class LoopbackRegistry(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send_body(self, code, data=b"", headers=None):
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD" and data:
            self.wfile.write(data)

    def parse_repo(self):
        path = self.path.split("?", 1)[0]
        if path == "/v2/":
            return "", "", ""
        rest = path.removeprefix("/v2/")
        for kind in ("/manifests/", "/blobs/uploads/", "/blobs/"):
            if kind in rest:
                repo, tail = rest.split(kind, 1)
                return repo, kind.strip("/"), tail
        return "", "", ""

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        if self.path.split("?", 1)[0] == "/v2/":
            return self.send_body(200, b"{}")
        repo, kind, tail = self.parse_repo()
        store = self.server.repos.get(repo, {"blobs": {}, "manifests": {}})
        if kind == "blobs":
            if tail not in store["blobs"]:
                return self.send_body(404)
            body = store["blobs"][tail]
            return self.send_body(200, body, {"Docker-Content-Digest": tail})
        if kind == "manifests":
            rec = store["manifests"].get(tail)
            if not rec:
                return self.send_body(404)
            mime, digest, body = rec
            return self.send_body(200, body, {"Content-Type": mime, "Docker-Content-Digest": digest})
        self.send_body(404)

    def do_POST(self):
        repo, kind, _ = self.parse_repo()
        if kind != "blobs/uploads":
            return self.send_body(404)
        self.server.seq += 1
        uid = str(self.server.seq)
        self.server.uploads[uid] = bytearray()
        loc = f"http://{self.server.addr}/v2/{repo}/blobs/uploads/{uid}"
        self.send_body(202, b"", {"Location": loc})

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length else b""
        repo, kind, tail = self.parse_repo()
        store = self.server.repos.setdefault(repo, {"blobs": {}, "manifests": {}})
        if kind == "blobs/uploads":
            buf = bytes(self.server.uploads.pop(tail, b"")) + body
            digest = "sha256:" + hashlib.sha256(buf).hexdigest()
            want = self.path.split("digest=", 1)[1].split("&", 1)[0]
            if want != digest:
                return self.send_body(400)
            store["blobs"][digest] = buf
            return self.send_body(201, b"", {"Docker-Content-Digest": digest})
        if kind == "manifests":
            mime = self.headers.get("Content-Type", "application/vnd.oci.image.manifest.v1+json")
            digest = "sha256:" + hashlib.sha256(body).hexdigest()
            store["manifests"][tail] = (mime, digest, body)
            store["manifests"][digest] = (mime, digest, body)
            return self.send_body(201, b"", {"Docker-Content-Digest": digest})
        self.send_body(404)


def z(*args, env=None, status=0):
    proc = subprocess.run([binary, *args], env=env, text=True, capture_output=True, timeout=60)
    assert proc.returncode == status, (args, proc.returncode, proc.stdout[-400:], proc.stderr[-800:])
    return proc.stdout.strip() if status == 0 else proc.stderr.strip()


def tree_entries(tar_path):
    entries = {}
    with tarfile.open(tar_path, "r:*") as tar:
        for m in tar.getmembers():
            name = m.name.lstrip("./")
            if not name or name in ("dev", "proc", "sys", "tmp", "run", "etc", "etc/resolv.conf", "etc/hosts", "etc/hostname"):
                continue
            payload = tar.extractfile(m).read() if m.isfile() else m.linkname.encode()
            entries[name] = (m.type, m.mode & 0o777, m.uid, m.gid, hashlib.sha256(payload).hexdigest())
    return entries


def exercise_working_containers_and_formats(root, host):
    base_tar = root / "seed.tar"
    bb_bytes = busybox.read_bytes()
    with tarfile.open(base_tar, "w") as tar:
        for rel, body, mode in (("bin/busybox", bb_bytes, 0o755), ("etc/seed", b"v1\n", 0o644)):
            ti = tarfile.TarInfo(rel)
            ti.size, ti.mode = len(body), mode
            tar.addfile(ti, io.BytesIO(body))
        sh = tarfile.TarInfo("bin/sh")
        sh.type, sh.linkname = tarfile.SYMTYPE, "busybox"
        tar.addfile(sh)
    z("import", base_tar, "local/seed:v1")

    # 1. Scripted working-container build from scratch (from, mount, umount, copy, add, run, config, commit).
    asset_dir = root / "assets"
    asset_dir.mkdir()
    (asset_dir / "alpha.txt").write_text("alpha\n")
    (asset_dir / "beta.txt").write_text("beta\n")
    (asset_dir / "owned.txt").write_text("custom-owner\n")

    scratch_id = z("builder", "from", "--name", "work-scratch", "--userns=single", "scratch")
    view = Path(z("mount", "--timeout=20", "work-scratch"))
    try:
        (view / "etc").mkdir()
        (view / "etc/mounted.conf").write_text("via-mount\n")
        assert "FilesystemBusy" in z("builder", "copy", "work-scratch", asset_dir / "alpha.txt", "/x", status=125)
        assert "FilesystemBusy" in z(" builder"[1:], "config", "--author=blocked", "work-scratch", status=125)
        assert "FilesystemBusy" in z("commit", "work-scratch", "local/blocked:v1", status=125)
    finally:
        z("umount", "work-scratch")
    assert not view.exists()

    z("builder", "copy", "--chmod=755", "work-scratch", busybox, "/bin/busybox")
    z("builder", "copy", "work-scratch", str(asset_dir) + "/*.txt", "/data/")
    z("builder", "add", "--chmod=640", "work-scratch", asset_dir / "owned.txt", "/etc/added.conf")
    z("builder", "config",
      "--author=zctr-parity",
      "--created-by=scripted-scratch",
      "--env", "KEEP=yes",
      "--env", "DROP=temp",
      "--workingdir", "/work",
      "--label", "org.zctr.suite=buildah",
      "--label", "org.zctr.drop=1",
      "--port", "8080/tcp",
      "--port", "9090/tcp",
      "--volume", "/var/data",
      "--stop-signal", "SIGINT",
      "work-scratch")
    z("builder", "config", "--env", "DROP-", "--label", "org.zctr.drop-", "--port", "9090/tcp-",
      "--cmd", "cat /work/stamp /etc/mounted.conf", "--shell", '["/bin/busybox","sh","-ec"]',
      "work-scratch")
    z("builder", "run", "--network=none", "-e", "STEP=ran", "work-scratch", "--",
      "/bin/busybox", "sh", "-ec", 'echo "$KEEP:$STEP:$(pwd)" > /work/stamp && test -z "${DROP:-}"')
    assert subprocess.run([binary, "builder", "run", "--network=none", "work-scratch",
                           "/bin/busybox", "sh", "-ec", "exit 42"], capture_output=True, timeout=15).returncode == 42

    oci_digest = z("commit", "--format=oci", "work-scratch", "local/from-scratch:oci")
    assert oci_digest.startswith("sha256:")
    docker_digest = z("commit", "--format=docker", "--squash", "--rm", "work-scratch", "local/from-scratch:docker")
    assert docker_digest.startswith("sha256:") and docker_digest != oci_digest
    assert "work-scratch" not in z("ps", "-a")

    for tag, want_mime in (("local/from-scratch:oci", "application/vnd.oci.image.manifest.v1+json"),
                           ("local/from-scratch:docker", "application/vnd.docker.distribution.manifest.v2+json")):
        raw_man = json.loads(z("manifest", "inspect", tag))
        assert raw_man["mediaType"] == want_mime
        assert z("run", "--rm", "--network=none", "--userns=single", "--pull=never", tag) == "yes:ran:/work\nvia-mount"
        meta = json.loads(z("image", "inspect", tag))
        assert meta["config"]["WorkingDir"] == "/work"
        assert meta["config"]["StopSignal"] == "SIGINT"
        assert meta["config"]["Labels"] == {"org.zctr.suite": "buildah"}
        assert list(meta["config"]["ExposedPorts"].keys()) == ["8080/tcp"]
        assert meta["config"]["Cmd"] == ["/bin/busybox", "sh", "-ec", "cat /work/stamp /etc/mounted.conf"]
        assert "/var/data" in meta["config"]["Volumes"]
        assert meta["environment_keys"] == ["KEEP"]

    # 2. Scripted working-container build from a base image + Containerfile Docker format + Registry push.
    base_work = z("from", "--name", "work-base", "--pull=never", "--userns=single", "local/seed:v1")
    z("builder", "copy", "--from=local/from-scratch:oci", "work-base", "/work/stamp", "/inherited")
    z("builder", "run", "--network=none", "work-base", "/bin/sh", "-ec", "rm /etc/seed && echo layered > /etc/layered")
    z("commit", "--squash", "--rm", "work-base", f"{host}/team/layered:v1")
    assert base_work not in z("ps", "-aq")
    assert len(json.loads(z("image", "inspect", f"{host}/team/layered:v1"))["layers"]) == 1
    pushed_docker = json.loads(z("push", "--format=docker", "--json", f"{host}/team/layered:v1"))
    assert pushed_docker["uploaded"] == 2
    remote_doc = json.loads(z("manifest", "inspect", f"docker://{host}/team/layered:v1"))
    assert remote_doc["mediaType"] == "application/vnd.docker.distribution.manifest.v2+json"

    cfile = root / "Containerfile.docker"
    cfile.write_text("""FROM local/seed:v1
COPY alpha.txt /alpha.txt
ENV BUILT_FMT=docker
CMD ["/bin/sh", "-ec", "cat /alpha.txt"]
""")
    z("build", "-f", cfile, "--format=docker", "--network=none", "--pull=never",
      "-t", f"{host}/team/cfile:docker", asset_dir)
    assert json.loads(z("manifest", "inspect", f"{host}/team/cfile:docker"))["mediaType"] == (
        "application/vnd.docker.distribution.manifest.v2+json"
    )
    z("push", f"{host}/team/cfile:docker")
    assert z("run", "--rm", "--network=none", "--userns=single", f"{host}/team/cfile:docker") == "alpha"


def exercise_multi_platform_manifests(root, host):
    ctx = root / "multi"
    ctx.mkdir()
    shutil.copyfile(busybox, ctx / "busybox")
    (ctx / "Containerfile").write_text("""FROM --platform=$TARGETPLATFORM scratch
ARG TARGETARCH
COPY --chmod=755 busybox /bin/busybox
ENV ARCH=$TARGETARCH
CMD ["/bin/busybox", "echo", "multi-ok"]
""")
    z("build", "--platform=linux/amd64", "--network=none", "-t", "local/mp:amd64", ctx)
    z("build", "--platform=linux/arm64", "--network=none", "-t", "local/mp:arm64", ctx)
    amd_digest = json.loads(z("image", "inspect", "--platform=linux/amd64", "local/mp:amd64"))["manifest_digest"]
    arm_digest = json.loads(z("image", "inspect", "--platform=linux/arm64", "local/mp:arm64"))["manifest_digest"]

    list_tag = f"{host}/team/mp:latest"
    idx_digest = z("manifest", "create", list_tag, "local/mp:amd64")
    assert idx_digest.startswith("sha256:")
    z("manifest", "add", list_tag, "local/mp:arm64")
    inspected = json.loads(z("manifest", "inspect", list_tag))
    assert [m["platform"]["architecture"] for m in inspected["manifests"]] == ["amd64", "arm64"]

    # GC must retain both platforms of the manifest list even after individual tags are removed.
    z("rmi", "local/mp:amd64")
    z("rmi", "local/mp:arm64")
    z("gc")
    assert json.loads(z("image", "inspect", "--platform=linux/arm64", list_tag))["manifest_digest"] == arm_digest
    assert json.loads(z("image", "inspect", "--platform=linux/amd64", list_tag))["manifest_digest"] == amd_digest

    # Round-trip multi-platform OCI directory and tar archive.
    oci_dir = root / "mp-oci-dir"
    oci_tar = root / "mp-oci.tar"
    z("save", "--format=oci-dir", "-o", oci_dir, list_tag)
    z("save", "-o", oci_tar, list_tag)

    # Push in both OCI Image Index and Docker Manifest List formats.
    pushed_oci = json.loads(z("manifest", "push", "--format=oci", "--json", list_tag))
    assert pushed_oci["uploaded"] >= 3
    pushed_dlist = json.loads(z("manifest", "push", "--format=docker", "--json", list_tag, f"{host}/team/mp:dockerlist"))
    assert pushed_dlist["digest"].startswith("sha256:")
    remote_dlist = json.loads(z("manifest", "inspect", f"docker://{host}/team/mp:dockerlist"))
    assert remote_dlist["mediaType"] == "application/vnd.docker.distribution.manifest.list.v2+json"
    assert len(remote_dlist["manifests"]) == 2

    # Remove arm64 entry and verify only amd64 remains.
    z("manifest", "remove", list_tag, arm_digest)
    after_rm = json.loads(z("manifest", "inspect", list_tag))
    assert [m["digest"] for m in after_rm["manifests"]] == [amd_digest]

    # Reload full multi-platform archive into a clean cache and verify both architectures.
    fresh_env = dict(os.environ, XDG_CACHE_HOME=str(root / "mp-fresh-cache"))
    z("load", "-i", oci_tar, "--name", "restored/mp:all", env=fresh_env)
    restored = json.loads(z("manifest", "inspect", "restored/mp:all", env=fresh_env))
    assert len(restored["manifests"]) == 2
    assert json.loads(z("image", "inspect", "--platform=linux/arm64", "restored/mp:all", env=fresh_env))["manifest_digest"] == arm_digest


def exercise_failure_cleanup(root):
    bad_tar = root / "archive.tar"
    with tarfile.open(bad_tar, "w") as t:
        ti = tarfile.TarInfo("a")
        ti.size = 1
        t.addfile(ti, io.BytesIO(b"x"))
    plain = root / "plain.txt"
    plain.write_text("x\n")

    assert "ImageNotCached" in z("from", "--pull=never", "missing/base:none", status=125)
    cid = z("from", "--name", "fail-check", "--userns=single", "scratch")
    assert "UserRequiresSubordinateIds" in z("builder", "copy", "--chown=1001:1002", "fail-check", plain, "/x", status=125)
    for args in (
        ("builder", "copy", "fail-check", root / "does-not-exist", "/out"),
        ("builder", "copy", "fail-check", "../escape", "/out"),
        ("builder", "copy", "fail-check", root / "cache/zctr", "/out"),
        ("builder", "add", "fail-check", bad_tar, "/out/"),
        ("builder", "add", "fail-check", "https://example.invalid/x", "/out"),
        ("builder", "config", "--port=99999", "fail-check"),
        ("builder", "config", "--env=1BAD=x", "fail-check"),
        ("builder", "run", "--network=none", "fail-check", "/missing-binary"),
        ("manifest", "add", "missing/list:v1", "local/seed:v1"),
    ):
        z(*args, status=125)

    # Verify persistent definition.json remains immutable if builder run is killed with SIGKILL.
    z("builder", "copy", "--chmod=755", "fail-check", busybox, "/bin/busybox")
    def_path = root / "data/zctr/containers" / cid / "definition.json"
    step_path = root / "run/zctr/containers" / cid / "step.json"
    before_def = json.loads(def_path.read_text())
    step_proc = subprocess.Popen([binary, "builder", "run", "--network=none", "fail-check", "/bin/busybox", "sleep", "30"],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    deadline = time.monotonic() + 5
    while not step_path.exists():
        assert time.monotonic() < deadline
        time.sleep(0.02)
    step_proc.send_signal(signal.SIGKILL)
    step_proc.wait(timeout=5)
    assert json.loads(def_path.read_text()) == before_def
    z("rm", "-f", cid)
    assert not list((root / "run/zctr/containers").iterdir())
    assert not list((root / "data/zctr/containers").iterdir())
    assert str(root) not in Path("/proc/self/mountinfo").read_text()


def compare_with_buildah(root, host):
    if not shutil.which("buildah") or "NoNewPrivs:\t1" in Path("/proc/self/status").read_text():
        print("Buildah comparison skipped (buildah absent or NoNewPrivs active)", flush=True)
        return
    b_env = {
        "HOME": str(root / "bhome"),
        "XDG_RUNTIME_DIR": str(root / "brun"),
        "XDG_CONFIG_HOME": str(root / "bcfg"),
        "XDG_CACHE_HOME": str(root / "bcache"),
        "XDG_DATA_HOME": str(root / "bdata"),
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    }
    for sub in ("bhome", "brun", "bcfg", "bcache", "bdata"):
        (root / sub).mkdir(mode=0o700, exist_ok=True)
    b_cmd = ["buildah", "unshare", "buildah", "--root", str(root / "bstorage"),
             "--runroot", str(root / "brunroot"), "--storage-driver=vfs"]
    try:
        # Build the exact same image from scratch via scripted commands in BOTH Buildah 1.33.7 and zctr.
        payload = root / "app.txt"
        payload.write_text("parity-payload\n")
        cmd_json = '["sh","-ec","printf \'%s:%s:%s:%s:%s\' \\"$APP_MODE\\" \\"$(pwd)\\" \\"$(stat -c %u:%g:%a /srv/app.txt)\\" \\"$(cat /srv/link.txt)\\" \\"$(cat /srv/gen.txt)\\""]'

        bcid = subprocess.check_output([*b_cmd, "from", "scratch"], env=b_env, text=True).strip()
        subprocess.run([*b_cmd, "copy", "--chmod", "0755", bcid, str(busybox), "/bin/busybox"], env=b_env, check=True)
        subprocess.run([*b_cmd, "run", "--isolation=chroot", bcid, "/bin/busybox", "mkdir", "-p", "/srv"], env=b_env, check=True)
        subprocess.run([*b_cmd, "copy", "--chown", "1001:1002", "--chmod", "0640", bcid, str(payload), "/srv/app.txt"], env=b_env, check=True)
        subprocess.run([*b_cmd, "run", "--isolation=chroot", bcid, "/bin/busybox", "sh", "-ec",
                        "ln -s app.txt /srv/link.txt && echo generated > /srv/gen.txt"], env=b_env, check=True)
        subprocess.run([*b_cmd, "config", "--env", "APP_MODE=prod", "--workingdir", "/srv",
                        "--label", "org.parity=1", "--port", "9000/tcp",
                        "--entrypoint", '["/bin/busybox"]', "--cmd", cmd_json, bcid], env=b_env, check=True)
        b_oci = root / "buildah-oci"
        subprocess.run([*b_cmd, "commit", "--rm", bcid, "local/b-scripted:v1"], env=b_env, check=True, capture_output=True)
        subprocess.run([*b_cmd, "push", "local/b-scripted:v1", f"oci:{b_oci}"], env=b_env, check=True, capture_output=True)

        zcid = z("from", "--name", "z-scripted", "scratch")
        z("builder", "copy", "--chmod=755", zcid, busybox, "/bin/busybox")
        z("builder", "run", "--network=none", zcid, "/bin/busybox", "mkdir", "-p", "/srv")
        z("builder", "copy", "--chown=1001:1002", "--chmod=640", zcid, payload, "/srv/app.txt")
        z("builder", "run", "--network=none", zcid, "/bin/busybox", "sh", "-ec",
          "ln -s app.txt /srv/link.txt && echo generated > /srv/gen.txt")
        z("builder", "config", "--env", "APP_MODE=prod", "--workingdir", "/srv",
          "--label", "org.parity=1", "--port", "9000/tcp",
          "--entrypoint", '["/bin/busybox"]', "--cmd", cmd_json, zcid)
        z("commit", "--rm", zcid, "local/z-scripted:v1")

        # Load Buildah's OCI image into zctr and compare config, file tree, ownership and runtime output!
        z("load", "-i", b_oci, "--name", "local/from-buildah:v1")
        z_meta = json.loads(z("image", "inspect", "local/z-scripted:v1"))["config"]
        b_meta = json.loads(z("image", "inspect", "local/from-buildah:v1"))["config"]
        for field in ("WorkingDir", "Entrypoint", "Cmd", "ExposedPorts"):
            assert z_meta[field] == b_meta[field], (field, z_meta[field], b_meta[field])
        assert b_meta["Labels"]["org.parity"] == z_meta["Labels"]["org.parity"] == "1"

        z_out = z("run", "--rm", "--network=none", "--pull=never", "local/z-scripted:v1")
        b_out = z("run", "--rm", "--network=none", "--pull=never", "local/from-buildah:v1")
        assert z_out == b_out == "prod:/srv:1001:1002:640:parity-payload:generated", (z_out, b_out)

        for idx, img_tag in enumerate(("local/z-scripted:v1", "local/from-buildah:v1")):
            c = z("create", "--network=none", img_tag)
            z("export", "-o", root / f"flat-{idx}.tar", c)
            z("rm", c)
        t0, t1 = tree_entries(root / "flat-0.tar"), tree_entries(root / "flat-1.tar")
        assert t0 == t1, ({k: t0.get(k) for k in set(t0) | set(t1) if t0.get(k) != t1.get(k)},
                          {k: t1.get(k) for k in set(t0) | set(t1) if t0.get(k) != t1.get(k)})

        # Also compare Containerfile builds (buildah bud vs zctr build).
        bud_ctx = root / "budctx"
        bud_ctx.mkdir()
        shutil.copyfile(busybox, bud_ctx / "busybox")
        shutil.copyfile(payload, bud_ctx / "app.txt")
        (bud_ctx / "Containerfile").write_text("""FROM scratch
COPY --chmod=755 busybox /bin/busybox
WORKDIR /srv
COPY --chown=1001:1002 --chmod=640 app.txt /srv/app.txt
ENV MODE=bud
CMD ["/bin/busybox", "stat", "-c", "%u:%g:%a", "/srv/app.txt"]
""")
        b_bud_oci = root / "buildah-bud-oci"
        subprocess.run([*b_cmd, "bud", "--layers=false", "-t", "local/b-bud:v1", str(bud_ctx)],
                       env=b_env, check=True, capture_output=True)
        subprocess.run([*b_cmd, "push", "local/b-bud:v1", f"oci:{b_bud_oci}"],
                       env=b_env, check=True, capture_output=True)
        z("build", "--network=none", "-t", "local/z-bud:v1", bud_ctx)
        z("load", "-i", b_bud_oci, "--name", "local/from-buildah-bud:v1")
        assert (z("run", "--rm", "--network=none", "local/z-bud:v1") ==
                z("run", "--rm", "--network=none", "local/from-buildah-bud:v1") == "1001:1002:640")

        # Verify Buildah can also inspect zctr's multi-platform list from the loopback registry!
        b_inspect = json.loads(subprocess.check_output(
            [*b_cmd, "manifest", "inspect", "--tls-verify=false", f"{host}/team/mp:latest"],
            env=b_env, text=True))
        assert {m["platform"]["architecture"] for m in b_inspect["manifests"]} == {"amd64", "arm64"}
        print("Direct file, ownership, config, Containerfile, manifest and runtime comparison with Buildah passed", flush=True)
    finally:
        subprocess.run(["buildah", "unshare", "rm", "-rf", str(root / "bstorage"), str(root / "brunroot")],
                       env=b_env, capture_output=True, timeout=15)


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), LoopbackRegistry) as srv:
    root = Path(tmp)
    for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"),
                   ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        os.environ["XDG_" + k] = str(root / sub)
    os.environ.pop("ZCTR_CONFIG", None)
    srv.addr = f"127.0.0.1:{srv.server_port}"
    srv.repos = {}
    srv.uploads = {}
    srv.seq = 0
    cfg_dir = root / "config/zctr"
    cfg_dir.mkdir(mode=0o700, parents=True)
    (cfg_dir / "registries.json").write_text(json.dumps([{"host": srv.addr, "http": True}]))
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    try:
        exercise_working_containers_and_formats(root, srv.addr)
        exercise_multi_platform_manifests(root, srv.addr)
        exercise_failure_cleanup(root)
        compare_with_buildah(root, srv.addr)
    finally:
        srv.shutdown()
        thread.join()
        for bundle in (root / "run/zctr/containers").glob("?" * 32):
            subprocess.run([binary, "rm", "-f", bundle.name], capture_output=True, timeout=15)
print("Scripted working-container builds, OCI/Docker formats, multi-platform manifests and cleanup passed")
