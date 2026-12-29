"""Skopeo 1.13.3 functional parity: zero-layer remote inspect/list-tags,
multi-platform copy/sync, format conversion, sigstore signing/trust policy
and selective remote deletion."""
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
import urllib.parse

binary = str(Path(sys.argv[1]).resolve())
busybox = Path(shutil.which("busybox"))
HOST_ARCH = "arm64" if platform.machine() in ("aarch64", "arm64") else "amd64"
OTHER_ARCH = "amd64" if HOST_ARCH == "arm64" else "arm64"


class RegistryHandler(BaseHTTPRequestHandler):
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
        if rest.endswith("/tags/list"):
            return rest.removesuffix("/tags/list"), "tags", ""
        for marker in ("/manifests/", "/blobs/uploads/", "/blobs/"):
            if marker in rest:
                repo, tail = rest.split(marker, 1)
                return repo, marker.strip("/"), tail
        return "", "", ""

    def do_HEAD(self):
        raw = urllib.parse.unquote(self.path.split("?", 1)[0])
        if raw.endswith("/manifests/toctou") and getattr(self.server, "toctou_head_digest", None):
            return self.reply(200, b"", {
                "Content-Type": "application/vnd.oci.image.manifest.v1+json",
                "Docker-Content-Digest": self.server.toctou_head_digest,
            })
        self.do_GET()

    def do_GET(self):
        repo, kind, tail = self.split_v2()
        if kind == "ping":
            return self.reply(200, b"{}")
        store = self.server.repos.get(repo)
        if kind == "tags":
            tags = sorted(store["tags"].keys()) if store else []
            # Exercise RFC 5988 pagination with page size 2.
            query = self.path.split("?", 1)[1] if "?" in self.path else ""
            last = ""
            for part in query.split("&"):
                if part.startswith("last="):
                    last = part.split("=", 1)[1]
            if last:
                tags = [t for t in tags if t > last]
            page = tags[:2]
            hdrs = {"Content-Type": "application/json"}
            if len(tags) > 2:
                hdrs["Link"] = f'</v2/{repo}/tags/list?n=2&last={page[-1]}>; rel="next"'
            body = json.dumps({"name": repo, "tags": page}).encode()
            return self.reply(200, body, hdrs)
        if not store:
            return self.reply(404)
        if kind == "blobs":
            if tail not in store["blobs"]:
                return self.reply(404)
            if tail in self.server.layer_digests and self.command == "GET":
                self.server.layer_gets += 1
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
            doc = json.loads(body)
            for layer in doc.get("layers", ()):
                if "tar" in layer.get("mediaType", ""):
                    self.server.layer_digests.add(layer["digest"])
            return self.reply(201, b"", {"Docker-Content-Digest": digest})
        self.reply(404)

    def do_DELETE(self):
        repo, kind, tail = self.split_v2()
        store = self.server.repos.get(repo)
        if not store or kind != "manifests":
            return self.reply(404)
        if tail.startswith("sha256:"):
            if tail not in store["manifests"]:
                return self.reply(404)
            del store["manifests"][tail]
            for tag in [t for t, d in store["tags"].items() if d == tail]:
                del store["tags"][tag]
            return self.reply(202)
        if tail not in store["tags"]:
            return self.reply(404)
        del store["tags"][tail]
        return self.reply(202)


def start_registry():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), RegistryHandler)
    srv.addr = f"127.0.0.1:{srv.server_port}"
    srv.repos = {}
    srv.uploads = {}
    srv.layer_digests = set()
    srv.layer_gets = 0
    srv.seq = 0
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    return srv, th


def z(*args, env=None, status=0):
    proc = subprocess.run([binary, *args], env=env, text=True, capture_output=True, timeout=60)
    assert proc.returncode == status, (args, proc.returncode, proc.stdout[-400:], proc.stderr[-800:])
    return proc.stdout.strip() if status == 0 else proc.stderr.strip()


def find_skopeo(root):
    existing = shutil.which("skopeo")
    if existing:
        return existing
    if os.environ.get("ZCTR_FETCH_SKOPEO") != "1":
        return None
    if not shutil.which("apt-get") or not shutil.which("dpkg-deb"):
        return None
    dl = root / "skopeo-pkg"
    dl.mkdir()
    res = subprocess.run(["apt-get", "download", "skopeo"], cwd=dl, capture_output=True, timeout=30)
    if res.returncode != 0:
        return None
    for deb in dl.glob("*.deb"):
        subprocess.run(["dpkg-deb", "--extract", str(deb), str(dl)], check=True)
    exe = dl / "usr/bin/skopeo"
    return str(exe) if exe.exists() else None


def seed_multiplatform_images(root, reg_a):
    ctx = root / "seed-ctx"
    ctx.mkdir()
    shutil.copyfile(busybox, ctx / "busybox")
    (ctx / "note").write_text("v1-payload\n")
    (ctx / "Containerfile").write_text("""FROM --platform=$TARGETPLATFORM scratch
ARG TARGETARCH
COPY --chmod=755 busybox /bin/busybox
COPY note /note
ENV TARGET_ARCH=$TARGETARCH
LABEL org.zctr.version=1.0
CMD ["/bin/busybox", "cat", "/note"]
""")
    z("build", "--platform=linux/amd64", "--network=none", "-t", "local/app:amd64", ctx)
    z("build", "--platform=linux/arm64", "--network=none", "-t", "local/app:arm64", ctx)
    idx_v1 = z("manifest", "create", f"{reg_a}/org/app:v1", "local/app:amd64", "local/app:arm64")
    z("manifest", "push", f"{reg_a}/org/app:v1")

    (ctx / "note").write_text("v2-payload\n")
    z("build", f"--platform=linux/{HOST_ARCH}", "--network=none", "-t", f"local/app2:{HOST_ARCH}", ctx)
    z("tag", f"local/app2:{HOST_ARCH}", f"{reg_a}/org/app:v2")
    idx_v2 = json.loads(z("push", "--json", f"{reg_a}/org/app:v2"))["digest"]
    z("tag", f"local/app2:{HOST_ARCH}", f"{reg_a}/org/app:latest")
    z("push", f"{reg_a}/org/app:latest")
    return idx_v1, idx_v2


def exercise_zero_layer_inspect_and_tags(root, srv_a):
    reg_a = srv_a.addr
    clean_env = dict(os.environ, XDG_CACHE_HOME=str(root / "empty-inspect-cache"))
    srv_a.layer_gets = 0

    # Paginated list-tags (3 tags across 2 HTTP pages of size 2) without downloading manifests or layers.
    listed = json.loads(z("image", "list-tags", f"docker://{reg_a}/org/app", env=clean_env))
    assert listed == {"Repository": f"{reg_a}/org/app", "Tags": ["latest", "v1", "v2"]}
    assert z("list-tags", "-q", f"docker://{reg_a}/org/app", env=clean_env).splitlines() == ["latest", "v1", "v2"]

    # Remote inspect of native and foreign platforms + raw + config without downloading layers!
    arm_info = json.loads(z("image", "inspect", "--platform=linux/arm64", f"docker://{reg_a}/org/app:v1", env=clean_env))
    assert arm_info["Architecture"] == "arm64" and arm_info["Labels"]["org.zctr.version"] == "1.0"
    assert "TARGET_ARCH" in arm_info["environment_keys"]
    raw_idx = json.loads(z("image", "inspect", "--raw", f"docker://{reg_a}/org/app:v1", env=clean_env))
    assert len(raw_idx["manifests"]) == 2
    raw_cfg = json.loads(z("image", "inspect", "--config", "--platform=linux/arm64", f"docker://{reg_a}/org/app:v1", env=clean_env))
    assert raw_cfg["architecture"] == "arm64"

    assert srv_a.layer_gets == 0, f"expected zero layer GETs, saw {srv_a.layer_gets}"
    assert not (root / "empty-inspect-cache/zctr").exists()


def exercise_copy_sync_formats(root, reg_a, reg_b, idx_v1):
    clean_env = dict(os.environ, XDG_CACHE_HOME=str(root / "stateless-cache"))

    # Multi-platform copy chain: registry A -> OCI layout -> OCI archive -> dir: -> registry B, preserving digests!
    oci_layout = root / "copy-oci"
    oci_tar = root / "copy-oci.tar"
    dir_layout = root / "copy-dir"
    assert z("copy", "--all", "--preserve-digests", f"docker://{reg_a}/org/app:v1", f"oci:{oci_layout}:v1", env=clean_env) == idx_v1
    assert z("copy", "--all", "--preserve-digests", f"oci:{oci_layout}", f"oci-archive:{oci_tar}:v1", env=clean_env) == idx_v1
    assert z("copy", "--all", "--preserve-digests", f"oci-archive:{oci_tar}", f"dir:{dir_layout}", env=clean_env) == idx_v1
    assert z("copy", "--all", "--preserve-digests", f"dir:{dir_layout}", f"docker://{reg_b}/mirror/app:v1", env=clean_env) == idx_v1
    assert not (root / "stateless-cache/zctr").exists()

    # Multi-tag OCI layout read/write: write both v1 (multi-platform) and v2 (single-platform) into one oci: layout!
    assert z("copy", f"docker://{reg_a}/org/app:v2", f"oci:{oci_layout}:v2", env=clean_env).startswith("sha256:")
    assert "TagRequired" in z("copy", f"oci:{oci_layout}", "containers-storage:bad/notag:v1", env=clean_env, status=125)
    assert "ImageReferenceNotFound" in z("copy", f"oci:{oci_layout}:missing", "containers-storage:bad/missing:v1", env=clean_env, status=125)
    assert z("copy", "--all", "--preserve-digests", f"oci:{oci_layout}:v1", f"dir:{root / 'from-multitag-v1'}", env=clean_env) == idx_v1
    z("copy", f"oci:{oci_layout}:v2", "containers-storage:restored/app:v2", env=clean_env)
    assert z("run", "--rm", "--network=none", "--userns=single", "--pull=never", "restored/app:v2", env=clean_env) == "v2-payload"

    # Protect engine storage ancestors and non-empty unrelated directories on dir: writes.
    assert "EngineStorageWriteForbidden" in z("copy", f"dir:{dir_layout}", f"dir:{root}", env=clean_env, status=125)
    unrelated = root / "non-empty-user-dir"
    unrelated.mkdir()
    (unrelated / "keep.txt").write_text("precious\n")
    assert "PathAlreadyExists" in z("copy", f"dir:{dir_layout}", f"dir:{unrelated}", env=clean_env, status=125)
    assert (unrelated / "keep.txt").read_text() == "precious\n"

    # Format conversion OCI -> Docker v2s2 manifest list, and --preserve-digests rejection on conversion.
    assert "CannotPreserveDigest" in z(
        "copy", "--all", "--preserve-digests", "--format=docker",
        f"docker://{reg_a}/org/app:v1", f"docker://{reg_b}/mirror/app:bad", env=clean_env, status=125
    )
    docker_list_digest = z(
        "copy", "--all", "--format=docker",
        f"docker://{reg_a}/org/app:v1", f"docker://{reg_b}/mirror/app:docker", env=clean_env
    )
    assert docker_list_digest != idx_v1
    remote_dlist = json.loads(z("image", "inspect", "--raw", f"docker://{reg_b}/mirror/app:docker", env=clean_env))
    assert remote_dlist["mediaType"] == "application/vnd.docker.distribution.manifest.list.v2+json"

    # Single-platform Docker archive round-trip into local storage and execution (without tag pollution).
    docker_tar = root / "single-docker.tar"
    z("copy", f"docker://{reg_b}/mirror/app:v1", f"docker-archive:{docker_tar}:app:v1", env=clean_env)
    z("copy", f"docker-archive:{docker_tar}", "containers-storage:restored/app:v1", env=clean_env)
    assert z("run", "--rm", "--network=none", "--userns=single", "--pull=never", "restored/app:v1", env=clean_env) == "v1-payload"
    refs_before = [r["reference"] for r in json.loads(z("images", "--json", env=clean_env))]
    z("copy", "containers-storage:restored/app:v1", f"oci-archive:{root / 'from-storage-oci.tar'}", env=clean_env)
    z("copy", "containers-storage:restored/app:v1", f"docker-archive:{root / 'from-storage-docker.tar'}:restored/app:v2", env=clean_env)
    refs_after = [r["reference"] for r in json.loads(z("images", "--json", env=clean_env))]
    assert refs_after == refs_before, (refs_before, refs_after)
    assert z("run", "--rm", "--network=none", "--userns=single", "--pull=never", "restored/app:v2", env=clean_env) == "v2-payload"

    # Multi-platform repository sync: docker -> dir -> docker, multi-tag oci -> docker, nested scoped dir, and digest sync.
    sync_dir = root / "sync-dir"
    z("sync", "--all", "--src", "docker", "--dest", "dir", f"{reg_a}/org/app", sync_dir, env=clean_env)
    z("sync", "--all", "--src", "dir", "--dest", "docker", sync_dir, f"{reg_b}/synced", env=clean_env)
    synced_tags = json.loads(z("list-tags", f"docker://{reg_b}/synced/app", env=clean_env))["Tags"]
    assert synced_tags == ["latest", "v1", "v2"]
    assert json.loads(z("image", "inspect", "--raw", f"docker://{reg_b}/synced/app:v1", env=clean_env)) == (
        json.loads(z("image", "inspect", "--raw", f"docker://{reg_a}/org/app:v1", env=clean_env))
    )
    z("sync", "--all", "--src", "oci", "--dest", "docker", oci_layout, f"{reg_b}/multitag-sync", env=clean_env)
    assert json.loads(z("list-tags", f"docker://{reg_b}/multitag-sync/copy-oci", env=clean_env))["Tags"] == ["v1", "v2"]
    scoped_dir = root / "scoped-dir"
    z("sync", "--scoped", "--src", "docker", "--dest", "dir", f"{reg_a}/org/app:v2", scoped_dir, env=clean_env)
    z("sync", "--src", "dir", "--dest", "docker", scoped_dir, f"{reg_b}/nested-sync", env=clean_env)
    assert json.loads(z("list-tags", f"docker://{reg_b}/nested-sync/app", env=clean_env))["Tags"] == ["v2"]
    z("sync", "--all", "--remove-signatures", "--src", "docker", "--dest", "docker",
      f"{reg_a}/org/app@{idx_v1}", f"{reg_b}/digest-sync", env=clean_env)
    assert json.loads(z("image", "inspect", "--raw", f"docker://{reg_b}/digest-sync/app@{idx_v1}", env=clean_env))["manifests"]


def exercise_signing_and_trust_policy(root, srv_a, srv_b, idx_v1):
    reg_a = srv_a.addr
    reg_b = srv_b.addr
    key1 = root / "key1"
    key2 = root / "key2"
    z("image", "keygen", "--output-prefix", key1)
    z("image", "keygen", "--output-prefix", key2)
    assert (root / "key1.key").stat().st_mode & 0o077 == 0
    # Partial failure cleanup on keygen when .pub already exists.
    (root / "partial-kp.pub").write_text("occupied\n")
    z("image", "keygen", "-o", root / "partial-kp", status=125)
    assert not (root / "partial-kp.key").exists()

    # Sign while copying to reg_b/trusted/app:v1, then co-sign with key2 so BOTH keys verify!
    z("copy", "--all", "--sign-key", f"{key1}.key", f"docker://{reg_a}/org/app:v1", f"docker://{reg_b}/trusted/app:v1")
    z("image", "sign", "--key", f"{key2}.key", f"docker://{reg_b}/trusted/app:v1")
    z("copy", "--all", f"docker://{reg_a}/org/app:v1", f"docker://{reg_b}/untrusted/app:v1")
    assert z("image", "verify", "--key", f"{key1}.pub", f"docker://{reg_b}/trusted/app:v1") == idx_v1
    assert z("image", "verify", "--key", f"{key2}.pub", f"docker://{reg_b}/trusted/app:v1") == idx_v1
    z("image", "keygen", "-o", root / "key3")
    assert "InvalidImageSignature" in z("image", "verify", "--key", f"{root / 'key3'}.pub", f"docker://{reg_b}/trusted/app:v1", status=125)
    assert "SignatureRequired" in z("image", "verify", "--key", f"{key1}.pub", f"docker://{reg_b}/untrusted/app:v1", status=125)

    # Prepend a broken signature layer to trusted/app:v1's .sig manifest and confirm valid layers still verify.
    sig_tag = f"sha256-{idx_v1[7:]}.sig"
    trusted_store = srv_b.repos["trusted/app"]
    orig_sig_dig = trusted_store["tags"][sig_tag]
    sig_mime, sig_raw = trusted_store["manifests"][orig_sig_dig]
    sig_doc = json.loads(sig_raw)
    sig_doc["layers"] = [{
        "mediaType": "application/vnd.dev.cosign.simplesigning.v1+json",
        "digest": "sha256:" + "f" * 64,
        "size": 32,
        "annotations": {"dev.cosignproject.cosign/signature": "AAAA"},
    }] + sig_doc["layers"]
    mixed_raw = json.dumps(sig_doc).encode()
    mixed_dig = "sha256:" + hashlib.sha256(mixed_raw).hexdigest()
    trusted_store["manifests"][mixed_dig] = (sig_mime, mixed_raw)
    trusted_store["tags"][sig_tag] = mixed_dig
    assert z("image", "verify", "--key", f"{key1}.pub", f"docker://{reg_b}/trusted/app:v1") == idx_v1

    blocked_dir = root / "copy-dir"
    policy_file = root / "policy.json"
    policy_file.write_text(json.dumps({
        "default": [{"type": "reject"}],
        "transports": {
            "docker": {
                "docker.io/library": [{"type": "reject"}],
                f"{reg_b}/trusted": [{
                    "type": "sigstoreSigned",
                    "keyPath": str(root / "key1.pub"),
                    "signedIdentity": {"type": "matchRepository"},
                }],
                f"{reg_b}/untrusted": [{
                    "type": "sigstoreSigned",
                    "keyPath": str(root / "key1.pub"),
                    "signedIdentity": {"type": "matchRepository"},
                }],
            },
            "dir": {
                str(blocked_dir): [{"type": "reject"}],
            },
        },
    }))

    # Valid signature passes policy; unsigned, unlisted, dir-rejected, docker.io-rejected and TOCTOU fail!
    out_oci = root / "verified-oci"
    assert z("copy", "--all", "--policy", policy_file, f"docker://{reg_b}/trusted/app:v1", f"oci:{out_oci}") == idx_v1
    assert "SignatureRequired" in z("copy", "--policy", policy_file, f"docker://{reg_b}/untrusted/app:v1", f"oci:{root / 'bad1'}", status=125)
    assert "PolicyRejectedImage" in z("copy", "--policy", policy_file, f"docker://{reg_a}/org/app:v1", f"oci:{root / 'bad2'}", status=125)
    assert "PolicyRejectedImage" in z("copy", "--policy", policy_file, f"dir:{blocked_dir}", f"dir:{root / 'bad3'}", status=125)

    # Even with default=insecureAcceptAnything, a docker.io/library reject scope blocks alpine:latest before network!
    hub_reject = root / "hub-reject.json"
    hub_reject.write_text(json.dumps({
        "default": [{"type": "insecureAcceptAnything"}],
        "transports": {"docker": {"docker.io/library": [{"type": "reject"}]}},
    }))
    assert "PolicyRejectedImage" in z("pull", "--policy", hub_reject, "alpine:latest", status=125)

    # Restore clean .sig before downstream Skopeo copy tests, and test TOCTOU defense on pull --policy!
    trusted_store["tags"][sig_tag] = orig_sig_dig
    unsigned_v2_dig = srv_a.repos["org/app"]["tags"]["v2"]
    trusted_store["manifests"][unsigned_v2_dig] = srv_a.repos["org/app"]["manifests"][unsigned_v2_dig]
    trusted_store["blobs"].update(srv_a.repos["org/app"]["blobs"])
    trusted_store["tags"]["toctou"] = unsigned_v2_dig
    srv_b.toctou_head_digest = idx_v1
    assert "SignatureRequired" in z("pull", "--policy", policy_file, f"{reg_b}/trusted/app:toctou", status=125)
    srv_b.toctou_head_digest = None
    del trusted_store["tags"]["toctou"]

    # Partially-signed multi-arch index: when only the host-arch member manifest is signed,
    # --platform=linux/<host> passes policy while --platform=linux/<other> and --all reject!
    z("copy", "--all", "--remove-signatures", f"docker://{reg_a}/org/app:v1", f"docker://{reg_b}/trusted/partial:v1")
    partial_doc = json.loads(z("image", "inspect", "--raw", f"docker://{reg_b}/trusted/partial:v1"))
    host_member = next(m["digest"] for m in partial_doc["manifests"] if m["platform"]["architecture"] == HOST_ARCH)
    z("tag", f"local/app:{HOST_ARCH}", f"{reg_b}/trusted/partial:{HOST_ARCH}-only")
    z("push", f"{reg_b}/trusted/partial:{HOST_ARCH}-only")
    z("image", "sign", "--key", f"{key1}.key", f"{reg_b}/trusted/partial:{HOST_ARCH}-only")
    z("image", "delete", "--tag-only", f"{reg_b}/trusted/partial:{HOST_ARCH}-only")
    assert z("copy", f"--platform=linux/{HOST_ARCH}", "--policy", policy_file,
             f"docker://{reg_b}/trusted/partial:v1", f"oci:{root / 'partial-host'}") == host_member
    assert "SignatureRequired" in z("copy", f"--platform=linux/{OTHER_ARCH}", "--policy", policy_file,
                                    f"docker://{reg_b}/trusted/partial:v1", f"oci:{root / 'bad-other'}", status=125)
    assert "SignatureRequired" in z("copy", "--all", "--policy", policy_file,
                                    f"docker://{reg_b}/trusted/partial:v1", f"oci:{root / 'bad-all'}", status=125)

    before_gets = srv_a.layer_gets
    assert "PolicyRejectedImage" in z("pull", "--policy", policy_file, f"{reg_a}/org/app:v1", status=125)
    assert srv_a.layer_gets == before_gets

    # Default $XDG_CONFIG_HOME/zctr/policy.json must also guard run, create, from and build pulls!
    pol_cfg = root / "pol-config"
    (pol_cfg / "zctr").mkdir(mode=0o700, parents=True)
    shutil.copyfile(root / "config/zctr/registries.json", pol_cfg / "zctr/registries.json")
    shutil.copyfile(policy_file, pol_cfg / "zctr/policy.json")
    pol_env = dict(os.environ, XDG_CONFIG_HOME=str(pol_cfg), XDG_CACHE_HOME=str(root / "pol-run-cache"))
    before_gets = srv_a.layer_gets
    assert "PolicyRejectedImage" in z("run", "--rm", "--network=none", "--userns=single", f"{reg_a}/org/app:v1", env=pol_env, status=125)
    assert "PolicyRejectedImage" in z("from", f"{reg_a}/org/app:v1", env=pol_env, status=125)
    pol_ctx = root / "pol-build-ctx"
    pol_ctx.mkdir()
    (pol_ctx / "Containerfile").write_text(f"FROM {reg_a}/org/app:v1\n")
    assert "PolicyRejectedImage" in z("build", "-t", "local/blocked:v1", pol_ctx, env=pol_env, status=125)
    assert srv_a.layer_gets == before_gets
    assert z("run", "--rm", "--network=none", "--userns=single", f"{reg_b}/trusted/app:v1", env=pol_env) == "v1-payload"


def exercise_selective_remote_deletion(reg_b, idx_v1):
    # Populate two tags sharing idx_v1, one distinct image v2 in same repo, and another repo sharing idx_v1.
    z("copy", "--all", f"docker://{reg_b}/mirror/app:v1", f"docker://{reg_b}/delrepo/app:v1")
    z("copy", "--all", f"docker://{reg_b}/mirror/app:v1", f"docker://{reg_b}/delrepo/app:alias")
    z("copy", f"docker://{reg_b}/synced/app:v2", f"docker://{reg_b}/delrepo/app:v2")
    z("copy", "--all", f"docker://{reg_b}/mirror/app:v1", f"docker://{reg_b}/keeprepo/app:v1")

    # 1. --tag-only deletes ONLY :alias while :v1 (same digest!) and :v2 remain intact.
    z("image", "delete", "--tag-only", f"docker://{reg_b}/delrepo/app:alias")
    assert json.loads(z("list-tags", f"docker://{reg_b}/delrepo/app"))["Tags"] == ["v1", "v2"]
    assert json.loads(z("image", "inspect", "--raw", f"docker://{reg_b}/delrepo/app:v1"))["manifests"]

    # 2. Digest deletion on delrepo/app:v1 deletes ONLY that image in delrepo; delrepo/app:v2 and keeprepo/app:v1 survive!
    deleted = z("image", "delete", f"docker://{reg_b}/delrepo/app:v1")
    assert deleted == idx_v1
    assert json.loads(z("list-tags", f"docker://{reg_b}/delrepo/app"))["Tags"] == ["v2"]
    assert "RegistryObjectNotFound" in z("image", "inspect", "--remote", f"docker://{reg_b}/delrepo/app:v1", status=125)
    # Surviving sibling v2 (sharing base busybox layer!) and keeprepo/app:v1 remain pullable and runnable.
    fresh = dict(os.environ, XDG_CACHE_HOME=str(Path(os.environ["XDG_RUNTIME_DIR"]).parent / "after-del-cache"))
    z("pull", f"{reg_b}/delrepo/app:v2", env=fresh)
    assert z("run", "--rm", "--network=none", "--userns=single", "--pull=never", f"{reg_b}/delrepo/app:v2", env=fresh) == "v2-payload"
    assert json.loads(z("image", "inspect", "--raw", f"docker://{reg_b}/keeprepo/app:v1", env=fresh))["manifests"]


def compare_with_skopeo(root, reg_a, reg_b, idx_v1):
    skopeo = find_skopeo(root)
    if not skopeo:
        print("Skopeo binary unavailable; direct Skopeo comparison skipped", flush=True)
        return

    def srun(*args, ok=True):
        res = subprocess.run([skopeo, *[str(a) for a in args]], text=True, capture_output=True)
        if ok and res.returncode != 0:
            raise AssertionError(f"skopeo {args} -> {res.returncode}\n{res.stdout}\n{res.stderr}")
        if not ok and res.returncode == 0:
            raise AssertionError(f"expected skopeo failure for {args}, got 0:\n{res.stdout}")
        return res.stdout.strip()

    ver = srun("--version")
    regd = root / "registries.d"
    regd.mkdir()
    (regd / "default.yaml").write_text("default-docker:\n  use-sigstore-attachments: true\n")

    # 1. Exact list-tags, raw manifest, and --config inspect parity.
    s_tags = json.loads(srun("list-tags", "--tls-verify=false", f"docker://{reg_a}/org/app"))
    z_tags = json.loads(z("list-tags", f"docker://{reg_a}/org/app"))
    assert s_tags == z_tags, (s_tags, z_tags)

    s_raw = json.loads(srun("inspect", "--raw", "--tls-verify=false", f"docker://{reg_a}/org/app:v1"))
    z_raw = json.loads(z("image", "inspect", "--raw", f"docker://{reg_a}/org/app:v1"))
    assert s_raw == z_raw

    s_cfg = json.loads(srun("inspect", "--config", "--raw", "--override-os", "linux",
                            "--override-arch", "arm64", "--tls-verify=false", f"docker://{reg_a}/org/app:v1"))
    z_cfg = json.loads(z("image", "inspect", "--config", "--platform", "linux/arm64", f"docker://{reg_a}/org/app:v1"))
    assert s_cfg == z_cfg

    # 2. Bidirectional sigstore signature verification (positive + wrong-key rejection)!
    # 2a. Multi-platform image signed by zctr -> cryptographically verified by Skopeo 1.13.3!
    z("image", "keygen", "-o", root / "zsig")
    z("image", "keygen", "-o", root / "wrongsig")
    z("image", "sign", "--key", root / "zsig.key", f"docker://{reg_b}/keeprepo/app:v1")
    # Also verify zctr copy --all preserves multi-arch .sig attachments across repositories!
    z("copy", "--all", "--preserve-digests", f"docker://{reg_b}/keeprepo/app:v1", f"docker://{reg_b}/keepcopy/app:v1")

    s_pol = root / "skopeo-policy.json"
    s_pol.write_text(json.dumps({
        "default": [{"type": "reject"}],
        "transports": {
            "docker": {
                f"{reg_b}/keeprepo": [{
                    "type": "sigstoreSigned",
                    "keyPath": str(root / "zsig.pub"),
                    "signedIdentity": {"type": "matchRepository"},
                }],
                f"{reg_b}/keepcopy": [{
                    "type": "sigstoreSigned",
                    "keyPath": str(root / "wrongsig.pub"),
                    "signedIdentity": {"type": "matchRepository"},
                }],
            },
        },
    }))
    srun(
        "--policy", s_pol, "--registries.d", regd, "copy", "--all",
        "--remove-signatures", "--src-tls-verify=false", "--dest-oci-accept-uncompressed-layers",
        f"docker://{reg_b}/keeprepo/app:v1", f"oci:{root / 'skopeo-verified-zctr'}"
    )
    # Wrong key in Skopeo policy rejects zctr-signed image!
    srun(
        "--policy", s_pol, "--registries.d", regd, "copy", "--all",
        "--remove-signatures", "--src-tls-verify=false", "--dest-oci-accept-uncompressed-layers",
        f"docker://{reg_b}/keepcopy/app:v1", f"oci:{root / 'skopeo-rejected-zctr'}",
        ok=False,
    )

    # 2b. Multi-platform image signed by Skopeo 1.13.3 -> cryptographically verified by zctr!
    pw = root / "pw"
    pw.write_text("")
    srun("generate-sigstore-key", "--output-prefix", root / "ssig", "--passphrase-file", pw)
    srun(
        "--insecure-policy", "--registries.d", regd, "copy", "--all",
        "--src-tls-verify=false", "--dest-tls-verify=false",
        "--sign-by-sigstore-private-key", root / "ssig.private",
        "--sign-passphrase-file", pw,
        f"docker://{reg_a}/org/app:v1", f"docker://{reg_b}/skopeo-signed/app:v1"
    )
    s_signed_raw = subprocess.check_output([skopeo, "inspect", "--raw", "--tls-verify=false",
                                            f"docker://{reg_b}/skopeo-signed/app:v1"])
    s_signed_digest = "sha256:" + hashlib.sha256(s_signed_raw).hexdigest()
    assert z("image", "verify", "--key", root / "ssig.pub", f"docker://{reg_b}/skopeo-signed/app:v1") == s_signed_digest
    assert "InvalidImageSignature" in z("image", "verify", "--key", root / "zsig.pub",
                                        f"docker://{reg_b}/skopeo-signed/app:v1", status=125)
    z_pol = root / "zctr-policy.json"
    z_pol.write_text(json.dumps({
        "default": [{"type": "reject"}],
        "transports": {
            "docker": {
                f"{reg_b}/skopeo-signed": [{
                    "type": "sigstoreSigned",
                    "keyPath": str(root / "ssig.pub"),
                    "signedIdentity": {"type": "matchRepository"},
                }],
            },
        },
    }))
    assert z("copy", "--all", "--preserve-digests", "--policy", z_pol,
             f"docker://{reg_b}/skopeo-signed/app:v1", f"oci:{root / 'zctr-verified-skopeo'}") == s_signed_digest

    # 3. Direct sync comparison against Skopeo 1.13.3 (tag set + manifest bytes + runtime execution).
    srun(
        "--insecure-policy", "--registries.d", regd, "sync", "--all", "--preserve-digests",
        "--src", "docker", "--dest", "docker",
        "--src-tls-verify=false", "--dest-tls-verify=false",
        f"{reg_b}/skopeo-signed/app", f"{reg_b}/skopeo-sync"
    )
    z("sync", "--all", "--preserve-digests", "--src", "docker", "--dest", "docker",
      f"{reg_b}/skopeo-signed/app", f"{reg_b}/zctr-sync")
    s_sync_tags = json.loads(z("list-tags", f"docker://{reg_b}/skopeo-sync/app"))["Tags"]
    z_sync_tags = json.loads(z("list-tags", f"docker://{reg_b}/zctr-sync/app"))["Tags"]
    assert s_sync_tags == z_sync_tags, (s_sync_tags, z_sync_tags)
    assert z("image", "inspect", "--raw", f"docker://{reg_b}/skopeo-sync/app:v1") == z("image", "inspect", "--raw", f"docker://{reg_b}/zctr-sync/app:v1")
    fresh = dict(os.environ, XDG_CACHE_HOME=str(root / "skopeo-run-cache"))
    z("pull", f"{reg_b}/zctr-sync/app:v1", env=fresh)
    assert z("run", "--rm", "--network=none", "--userns=single", "--pull=never",
             f"{reg_b}/zctr-sync/app:v1", env=fresh) == "v1-payload"

    print(f"Direct manifest, tag, copy, sync, and bidirectional ECDSA P-256 sigstore verification with {ver} passed", flush=True)


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"),
                   ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        os.environ["XDG_" + k] = str(root / sub)
    os.environ.pop("ZCTR_CONFIG", None)
    srv_a, th_a = start_registry()
    srv_b, th_b = start_registry()
    cfg_dir = root / "config/zctr"
    cfg_dir.mkdir(mode=0o700, parents=True)
    (cfg_dir / "registries.json").write_text(json.dumps([
        {"host": srv_a.addr, "http": True},
        {"host": srv_b.addr, "http": True},
    ]))
    try:
        idx_v1, _ = seed_multiplatform_images(root, srv_a.addr)
        exercise_zero_layer_inspect_and_tags(root, srv_a)
        exercise_copy_sync_formats(root, srv_a.addr, srv_b.addr, idx_v1)
        exercise_signing_and_trust_policy(root, srv_a, srv_b, idx_v1)
        exercise_selective_remote_deletion(srv_b.addr, idx_v1)
        compare_with_skopeo(root, srv_a.addr, srv_b.addr, idx_v1)
        run_zctr = root / "run/zctr"
        if run_zctr.exists():
            leftovers = [p.name for p in run_zctr.iterdir() if p.name.startswith("copy-")]
            assert not leftovers, leftovers
        partials = list(root.rglob("*.partial-*"))
        assert not partials, partials
        assert not (root / "bad1").exists() and not (root / "bad2").exists()
    finally:
        srv_a.shutdown()
        srv_b.shutdown()
        th_a.join()
        th_b.join()
print("Zero-layer remote inspect/list-tags, multi-platform copy/sync, sigstore policy and selective delete passed")
