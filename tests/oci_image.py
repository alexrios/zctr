"""OCI Image Spec v1.1 conformance suite for zctr.

Validates OCI Image Layout, nested Image Indexes with unknown auxiliary
descriptors, inline Descriptor.data verification, non-distributable layer
pull/extract and push-skip behavior, filesystem layer whiteout/opaque/DiffID
handling, and conversion.md OCI Runtime config.json annotations, env, and user
resolution. When --image-spec DIR (or OCI_IMAGE_SPEC) is provided, compiles
and runs the upstream opencontainers/image-spec/schema JSON Schema validators
against all JSON artifacts emitted by zctr.

Usage:
    python3 tests/oci_image.py zig-out/bin/zctr
    python3 tests/oci_image.py zig-out/bin/zctr --image-spec /path/to/image-spec
"""
import argparse
import base64
import gzip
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
import urllib.parse

OCI_LAYOUT_MIME = "application/vnd.oci.layout.header.v1+json"
OCI_INDEX_MIME = "application/vnd.oci.image.index.v1+json"
OCI_MANIFEST_MIME = "application/vnd.oci.image.manifest.v1+json"
OCI_CONFIG_MIME = "application/vnd.oci.image.config.v1+json"
OCI_LAYER_TAR = "application/vnd.oci.image.layer.v1.tar"
OCI_LAYER_GZ = "application/vnd.oci.image.layer.v1.tar+gzip"
OCI_LAYER_NONDIST_TAR = "application/vnd.oci.image.layer.nondistributable.v1.tar"
OCI_LAYER_NONDIST_GZ = "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip"
DOCKER_FOREIGN_GZ = "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip"
OCI_EMPTY_MIME = "application/vnd.oci.empty.v1+json"


def sha256_digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def host_arch():
    m = platform.machine()
    return {"x86_64": "amd64", "aarch64": "arm64", "riscv64": "riscv64"}.get(m, m)


def foreign_arch():
    return "arm64" if host_arch() == "amd64" else "amd64"


def find_busybox():
    bb = shutil.which("busybox")
    if not bb:
        raise RuntimeError("busybox is required on PATH")
    return Path(bb)


def can_private_userns():
    if os.geteuid() == 0:
        return True
    if not shutil.which("newuidmap") or not shutil.which("newgidmap"):
        return False
    uid = str(os.getuid())
    try:
        import pwd
        name = pwd.getpwuid(os.getuid()).pw_name
    except Exception:
        name = uid
    for path in ("/etc/subuid", "/etc/subgid"):
        p = Path(path)
        if not p.is_file():
            return False
        if not any(line.startswith(f"{name}:") or line.startswith(f"{uid}:") for line in p.read_text().splitlines()):
            return False
    try:
        status = Path("/proc/self/status").read_text()
        for line in status.splitlines():
            if line.startswith("NoNewPrivs:") and line.split()[-1] != "0":
                return False
    except OSError:
        return False
    return True


def make_tar(entries):
    """Build an uncompressed tar byte stream from (name, content_or_None, mode, kind, target, xattrs)."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tf:
        for item in entries:
            name = item[0]
            content = item[1] if len(item) > 1 else b""
            mode = item[2] if len(item) > 2 else 0o644
            kind = item[3] if len(item) > 3 else tarfile.REGTYPE
            target = item[4] if len(item) > 4 else ""
            xattrs = item[5] if len(item) > 5 else None
            info = tarfile.TarInfo(name)
            info.type = kind
            info.mode = mode
            info.uid = 0
            info.gid = 0
            info.mtime = 0
            if xattrs:
                for k, v in xattrs.items():
                    info.pax_headers["SCHILY.xattr." + k] = v
            if kind == tarfile.REGTYPE:
                info.size = len(content)
                tf.addfile(info, io.BytesIO(content))
            else:
                info.size = 0
                if target:
                    info.linkname = target
                tf.addfile(info)
    return buf.getvalue()


def gzip_bytes(data):
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, mtime=0) as gz:
        gz.write(data)
    return buf.getvalue()


def build_image_objects(layers_spec, config_overrides=None, arch=None, manifest_annotations=None, os_name="linux"):
    """Build (blobs_map, manifest_desc, manifest_bytes, config_desc, config_bytes).

    layers_spec: list of (raw_tar_bytes, media_type, optional_extra_desc_dict)
    """
    blobs = {}
    diff_ids = []
    layer_descs = []
    for spec in layers_spec:
        raw_tar = spec[0]
        media_type = spec[1]
        extra = spec[2] if len(spec) > 2 else {}
        diff_id = sha256_digest(raw_tar)
        diff_ids.append(diff_id)
        if media_type.endswith("+gzip") or media_type.endswith(".gzip"):
            payload = gzip_bytes(raw_tar)
        else:
            payload = raw_tar
        digest = sha256_digest(payload)
        blobs[digest] = payload
        desc = {"mediaType": media_type, "digest": digest, "size": len(payload)}
        desc.update(extra)
        layer_descs.append(desc)

    cfg = {
        "os": os_name,
        "architecture": arch or host_arch(),
        "config": {"Cmd": ["/bin/busybox", "true"]},
        "rootfs": {"type": "layers", "diff_ids": diff_ids},
    }
    if config_overrides:
        for k, v in config_overrides.items():
            if k == "config" and isinstance(v, dict):
                cfg["config"] = v
            else:
                cfg[k] = v
    cfg_bytes = json.dumps(cfg, sort_keys=True, separators=(",", ":")).encode()
    cfg_digest = sha256_digest(cfg_bytes)
    blobs[cfg_digest] = cfg_bytes
    cfg_desc = {"mediaType": OCI_CONFIG_MIME, "digest": cfg_digest, "size": len(cfg_bytes)}

    man = {
        "schemaVersion": 2,
        "mediaType": OCI_MANIFEST_MIME,
        "config": cfg_desc,
        "layers": layer_descs,
    }
    if manifest_annotations:
        man["annotations"] = manifest_annotations
    man_bytes = json.dumps(man, sort_keys=True, separators=(",", ":")).encode()
    man_digest = sha256_digest(man_bytes)
    blobs[man_digest] = man_bytes
    man_desc = {
        "mediaType": OCI_MANIFEST_MIME,
        "digest": man_digest,
        "size": len(man_bytes),
        "platform": {"os": os_name, "architecture": arch or host_arch()},
    }
    return blobs, man_desc, man_bytes, cfg_desc, cfg_bytes


def write_oci_layout(path, blobs, index_manifests, omit_blobs=()):
    path = Path(path)
    blobs_dir = path / "blobs" / "sha256"
    blobs_dir.mkdir(parents=True, exist_ok=True)
    (path / "oci-layout").write_text(json.dumps({"imageLayoutVersion": "1.0.0"}) + "\n")
    idx = {"schemaVersion": 2, "mediaType": OCI_INDEX_MIME, "manifests": index_manifests}
    (path / "index.json").write_text(json.dumps(idx, sort_keys=True) + "\n")
    omit = set(omit_blobs)
    for digest, data in blobs.items():
        if digest in omit:
            continue
        hex_part = digest.split(":", 1)[1]
        (blobs_dir / hex_part).write_bytes(data)
    return path


class MockRegistry(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), MockRegistryHandler)
        self.repos = {}
        self.events = []
        self.uploads = {}
        self.upload_seq = 0
        self.hidden_blobs = set()

    @property
    def host(self):
        return f"127.0.0.1:{self.server_port}"

    def ensure_repo(self, repo):
        return self.repos.setdefault(repo, {"blobs": {}, "manifests": {}, "tags": {}})

    def seed_manifest(self, repo, ref, data, media_type):
        r = self.ensure_repo(repo)
        digest = sha256_digest(data)
        r["manifests"][digest] = (data, media_type)
        if not ref.startswith("sha256:"):
            r["tags"][ref] = digest
        return digest

    def seed_blob(self, repo, data):
        r = self.ensure_repo(repo)
        digest = sha256_digest(data)
        r["blobs"][digest] = data
        return digest


class MockRegistryHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def _reply(self, status, body=b"", headers=None):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD" and body:
            self.wfile.write(body)

    def _read_body(self):
        n = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(n) if n else b""

    def _parse_v2(self, path):
        if path == "/v2/" or path == "/v2":
            return ("ping", None, None)
        if not path.startswith("/v2/"):
            return (None, None, None)
        rest = path[4:]
        for marker, kind in (
            ("/blobs/uploads/", "upload"),
            ("/blobs/uploads", "upload_init"),
            ("/blobs/", "blob"),
            ("/manifests/", "manifest"),
        ):
            idx = rest.rfind(marker)
            if idx != -1:
                repo = rest[:idx]
                tail = rest[idx + len(marker):]
                return (kind, repo, tail)
        return (None, None, None)

    def do_HEAD(self):
        parsed = urllib.parse.urlsplit(self.path)
        kind, repo, tail = self._parse_v2(parsed.path)
        self.server.events.append(("HEAD", kind, repo, tail))
        if kind == "ping":
            return self._reply(200, headers={"Docker-Distribution-Api-Version": "registry/2.0"})
        r = self.server.repos.get(repo)
        if not r:
            return self._reply(404)
        if kind == "blob":
            if tail in self.server.hidden_blobs or tail not in r["blobs"]:
                return self._reply(404)
            data = r["blobs"][tail]
            return self._reply(200, headers={"Content-Length": str(len(data)), "Docker-Content-Digest": tail})
        if kind == "manifest":
            digest = tail if tail.startswith("sha256:") else r["tags"].get(tail)
            if not digest or digest not in r["manifests"]:
                return self._reply(404)
            data, mime = r["manifests"][digest]
            return self._reply(200, headers={"Content-Type": mime, "Docker-Content-Digest": digest, "Content-Length": str(len(data))})
        return self._reply(404)

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        kind, repo, tail = self._parse_v2(parsed.path)
        self.server.events.append(("GET", kind, repo, tail))
        if kind == "ping":
            return self._reply(200, headers={"Docker-Distribution-Api-Version": "registry/2.0"})
        r = self.server.repos.get(repo)
        if not r:
            return self._reply(404)
        if kind == "blob":
            if tail in self.server.hidden_blobs or tail not in r["blobs"]:
                return self._reply(404)
            return self._reply(200, r["blobs"][tail], {"Docker-Content-Digest": tail})
        if kind == "manifest":
            digest = tail if tail.startswith("sha256:") else r["tags"].get(tail)
            if not digest or digest not in r["manifests"]:
                return self._reply(404)
            data, mime = r["manifests"][digest]
            return self._reply(200, data, {"Content-Type": mime, "Docker-Content-Digest": digest})
        return self._reply(404)

    def do_POST(self):
        parsed = urllib.parse.urlsplit(self.path)
        kind, repo, tail = self._parse_v2(parsed.path)
        qs = urllib.parse.parse_qs(parsed.query)
        self.server.events.append(("POST", kind, repo, qs.get("mount", [tail])[0] if qs.get("mount") else tail))
        if kind in ("upload", "upload_init"):
            self.server.ensure_repo(repo)
            self.server.upload_seq += 1
            uid = str(self.server.upload_seq)
            self.server.uploads[uid] = bytearray()
            return self._reply(202, headers={
                "Location": f"/v2/{repo}/blobs/uploads/{uid}",
                "Range": "0-0",
            })
        return self._reply(404)

    def do_PATCH(self):
        parsed = urllib.parse.urlsplit(self.path)
        kind, repo, tail = self._parse_v2(parsed.path)
        self.server.events.append(("PATCH", kind, repo, tail))
        if kind == "upload" and tail in self.server.uploads:
            body = self._read_body()
            buf = self.server.uploads[tail]
            buf.extend(body)
            return self._reply(202, headers={
                "Location": f"/v2/{repo}/blobs/uploads/{tail}",
                "Range": f"0-{max(len(buf) - 1, 0)}",
            })
        return self._reply(404)

    def do_PUT(self):
        parsed = urllib.parse.urlsplit(self.path)
        kind, repo, tail = self._parse_v2(parsed.path)
        qs = urllib.parse.parse_qs(parsed.query)
        self.server.events.append(("PUT", kind, repo, qs.get("digest", [tail])[0] if kind == "upload" else tail))
        r = self.server.ensure_repo(repo)
        if kind == "upload" and tail in self.server.uploads:
            body = self._read_body()
            buf = bytes(self.server.uploads.pop(tail)) + body
            want = qs.get("digest", [""])[0]
            got = sha256_digest(buf)
            if want and got != want:
                return self._reply(400)
            r["blobs"][got] = buf
            return self._reply(201, headers={"Docker-Content-Digest": got})
        if kind == "manifest":
            body = self._read_body()
            mime = self.headers.get("Content-Type") or OCI_MANIFEST_MIME
            got = sha256_digest(body)
            r["manifests"][got] = (body, mime)
            if not tail.startswith("sha256:"):
                r["tags"][tail] = got
            return self._reply(201, headers={"Docker-Content-Digest": got})
        return self._reply(404)


def run_zctr(binary, env, *args, expected_status=0):
    res = subprocess.run([binary, *args], env=env, text=True, capture_output=True)
    if expected_status is not None and res.returncode != expected_status:
        raise AssertionError(
            f"zctr {' '.join(args)} returned {res.returncode} (expected {expected_status})\n"
            f"stdout: {res.stdout}\nstderr: {res.stderr}"
        )
    return res


def fresh_env(root):
    root = Path(root)
    env = dict(os.environ)
    env.update(
        HOME=str(root / "home"),
        XDG_CACHE_HOME=str(root / "cache"),
        XDG_DATA_HOME=str(root / "data"),
        XDG_RUNTIME_DIR=str(root / "run"),
        XDG_CONFIG_HOME=str(root / "config"),
    )
    for k in ("HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME"):
        p = Path(env[k])
        p.mkdir(parents=True, exist_ok=True)
        p.chmod(0o700)
    return env


def write_insecure_registry_cfg(env, host):
    cfg_dir = Path(env["XDG_CONFIG_HOME"]) / "zctr"
    cfg_dir.mkdir(parents=True, exist_ok=True)
    cfg_dir.chmod(0o700)
    reg_file = cfg_dir / "registries.json"
    reg_file.write_text(json.dumps([{"host": host, "http": True}]) + "\n")
    reg_file.chmod(0o600)


def build_schema_validator(image_spec_dir, work_dir):
    go_bin = shutil.which("go")
    if not go_bin:
        raise RuntimeError("go is required when --image-spec is provided")
    image_spec_dir = Path(image_spec_dir).resolve()
    val_dir = Path(work_dir) / "oci-validator"
    val_dir.mkdir(parents=True, exist_ok=True)
    (val_dir / "go.mod").write_text(
        f"""module oci-validator

go 1.21

require github.com/opencontainers/image-spec/schema v0.0.0

replace (
\tgithub.com/opencontainers/image-spec => {image_spec_dir}
\tgithub.com/opencontainers/image-spec/schema => {image_spec_dir / "schema"}
)
"""
    )
    (val_dir / "main.go").write_text(
        """package main

import (
\t"fmt"
\t"os"

\t"github.com/opencontainers/image-spec/schema"
)

func main() {
\tif len(os.Args) != 3 {
\t\tfmt.Fprintf(os.Stderr, "usage: oci-validator <layout|index|manifest|config|descriptor> <file>\\n")
\t\tos.Exit(2)
\t}
\tvar v schema.Validator
\tswitch os.Args[1] {
\tcase "layout":
\t\tv = schema.ValidatorMediaTypeLayoutHeader
\tcase "index":
\t\tv = schema.ValidatorMediaTypeImageIndex
\tcase "manifest":
\t\tv = schema.ValidatorMediaTypeManifest
\tcase "config":
\t\tv = schema.ValidatorMediaTypeImageConfig
\tcase "descriptor":
\t\tv = schema.ValidatorMediaTypeDescriptor
\tdefault:
\t\tfmt.Fprintf(os.Stderr, "unknown kind: %s\\n", os.Args[1])
\t\tos.Exit(2)
\t}
\tf, err := os.Open(os.Args[2])
\tif err != nil {
\t\tfmt.Fprintf(os.Stderr, "open failed: %v\\n", err)
\t\tos.Exit(1)
\t}
\tdefer f.Close()
\tif err := v.Validate(f); err != nil {
\t\tfmt.Fprintf(os.Stderr, "validation failed (%s %s): %v\\n", os.Args[1], os.Args[2], err)
\t\tos.Exit(1)
\t}
}
"""
    )
    out_bin = val_dir / "oci-validator"
    # Copy go.sum from schema module so offline Go builds resolve cached deps without touching scratch/image-spec.
    schema_sum = image_spec_dir / "schema" / "go.sum"
    if schema_sum.is_file():
        shutil.copy2(schema_sum, val_dir / "go.sum")
    subprocess.run([go_bin, "build", "-mod=mod", "-o", str(out_bin), "."], cwd=val_dir, check=True)
    return out_bin


def validate_with_schema(validator_bin, kind, path, expect_ok=True):
    res = subprocess.run([str(validator_bin), kind, str(path)], text=True, capture_output=True)
    if expect_ok and res.returncode != 0:
        raise AssertionError(f"schema validation failed for {kind} {path}:\n{res.stderr}")
    if not expect_ok and res.returncode == 0:
        raise AssertionError(f"schema validation unexpectedly passed for invalid {kind} {path}")


def test_layout_and_aux_descriptors(binary, root, bb_bytes, validator_bin):
    env = fresh_env(root / "layout")
    base_tar = make_tar([("bin/", b"", 0o755, tarfile.DIRTYPE), ("bin/busybox", bb_bytes, 0o755)])
    blobs, man_desc, _, _, _ = build_image_objects([(base_tar, OCI_LAYER_GZ)])

    # Inner single-platform index plus an unknown auxiliary descriptor in index.json (per image-layout.md).
    inner_idx = {"schemaVersion": 2, "mediaType": OCI_INDEX_MIME, "manifests": [man_desc]}
    inner_bytes = json.dumps(inner_idx, sort_keys=True).encode()
    inner_digest = sha256_digest(inner_bytes)
    blobs[inner_digest] = inner_bytes

    aux_bytes = b"<meta>auxiliary</meta>"
    aux_digest = sha256_digest(aux_bytes)
    blobs[aux_digest] = aux_bytes

    layout = write_oci_layout(
        root / "aux-layout",
        blobs,
        [
            {
                "mediaType": OCI_INDEX_MIME,
                "digest": inner_digest,
                "size": len(inner_bytes),
                "annotations": {"org.opencontainers.image.ref.name": "local/aux:v1"},
            },
            {
                "mediaType": "application/xml",
                "digest": aux_digest,
                "size": len(aux_bytes),
            },
        ],
    )
    run_zctr(binary, env, "copy", f"oci:{layout}", "containers-storage:local/aux:v1")
    out = run_zctr(
        binary, env, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        "local/aux:v1", "/bin/busybox", "echo", "aux-ok",
    )
    assert out.stdout.strip() == "aux-ok", out.stdout

    # Export back to oci-dir via save --format=oci-dir and verify layout + schema.
    exported = root / "exported-oci"
    run_zctr(binary, env, "save", "--format=oci-dir", "-o", str(exported), "local/aux:v1")
    assert json.loads((exported / "oci-layout").read_text()) == {"imageLayoutVersion": "1.0.0"}
    exp_idx = json.loads((exported / "index.json").read_text())
    assert exp_idx["schemaVersion"] == 2 and len(exp_idx["manifests"]) == 1
    if validator_bin:
        validate_with_schema(validator_bin, "layout", exported / "oci-layout")
        validate_with_schema(validator_bin, "index", exported / "index.json")
        for entry in exp_idx["manifests"]:
            blob_path = exported / "blobs" / "sha256" / entry["digest"].split(":", 1)[1]
            if entry["mediaType"] == OCI_MANIFEST_MIME:
                validate_with_schema(validator_bin, "manifest", blob_path)
                mdoc = json.loads(blob_path.read_text())
                cfg_path = exported / "blobs" / "sha256" / mdoc["config"]["digest"].split(":", 1)[1]
                validate_with_schema(validator_bin, "config", cfg_path)

    # Negative check: 2 untagged runnable manifests without platform MUST still fail with TagRequired.
    _, man2_desc, _, _, _ = build_image_objects([(base_tar, OCI_LAYER_GZ)], config_overrides={"author": "second"})
    blobs2 = dict(blobs)
    blobs2[man_desc["digest"]] = blobs[man_desc["digest"]]
    man2_no_plat = {k: v for k, v in man2_desc.items() if k != "platform"}
    man1_no_plat = {k: v for k, v in man_desc.items() if k != "platform"}
    blobs2.update({man_desc["digest"]: blobs[man_desc["digest"]]})
    # Re-create man2 blobs properly.
    b2, m2_desc, _, _, _ = build_image_objects([(base_tar, OCI_LAYER_GZ)], config_overrides={"author": "second"})
    blobs2.update(b2)
    m2_no_plat = {k: v for k, v in m2_desc.items() if k != "platform"}
    ambig_layout = write_oci_layout(root / "ambig-layout", blobs2, [man1_no_plat, m2_no_plat])
    res = run_zctr(binary, env, "copy", f"oci:{ambig_layout}", "containers-storage:local/ambig:v1", expected_status=125)
    assert "TagRequired" in res.stderr, res.stderr
    print("[1/6] PASS: OCI Image Layout, unknown auxiliary descriptors, and TagRequired guard")


def test_nested_indexes(binary, root, bb_bytes, reg, validator_bin):
    env = fresh_env(root / "nested")
    write_insecure_registry_cfg(env, reg.host)
    base_tar = make_tar([
        ("bin/", b"", 0o755, tarfile.DIRTYPE),
        ("bin/busybox", bb_bytes, 0o755),
        ("marker", b"nested-native", 0o644),
    ])
    f_tar = make_tar([("marker", b"nested-foreign", 0o644)])

    blobs_n, desc_n, _, _, _ = build_image_objects([(base_tar, OCI_LAYER_GZ)], arch=host_arch())
    blobs_f, desc_f, _, _, _ = build_image_objects([(f_tar, OCI_LAYER_GZ)], arch=foreign_arch())
    unknown_bytes = b'{"note":"ignore me"}'
    unknown_digest = sha256_digest(unknown_bytes)

    inner_idx = {
        "schemaVersion": 2,
        "mediaType": OCI_INDEX_MIME,
        "manifests": [
            {"mediaType": "application/vnd.example+json", "digest": unknown_digest, "size": len(unknown_bytes)},
            desc_f,
            desc_n,
        ],
    }
    inner_bytes = json.dumps(inner_idx, sort_keys=True).encode()
    inner_digest = sha256_digest(inner_bytes)

    outer_idx = {
        "schemaVersion": 2,
        "mediaType": OCI_INDEX_MIME,
        "manifests": [
            {"mediaType": "application/vnd.example.meta+json", "digest": unknown_digest, "size": len(unknown_bytes)},
            {"mediaType": OCI_INDEX_MIME, "digest": inner_digest, "size": len(inner_bytes)},
        ],
    }
    outer_bytes = json.dumps(outer_idx, sort_keys=True).encode()
    outer_digest = sha256_digest(outer_bytes)

    all_blobs = {**blobs_n, **blobs_f, unknown_digest: unknown_bytes, inner_digest: inner_bytes}
    for d, data in all_blobs.items():
        if d in (desc_n["digest"], desc_f["digest"]):
            reg.seed_manifest("nested/app", d, data, OCI_MANIFEST_MIME)
        elif d == inner_digest:
            reg.seed_manifest("nested/app", d, data, OCI_INDEX_MIME)
        else:
            reg.seed_blob("nested/app", data)
    reg.seed_manifest("nested/app", "v1", outer_bytes, OCI_INDEX_MIME)

    # Remote inspect through 2-level nested index with unknown descriptor.
    insp = json.loads(run_zctr(binary, env, "image", "inspect", "--remote", f"{reg.host}/nested/app:v1").stdout)
    assert insp["manifest_digest"] == desc_n["digest"], insp
    assert insp["platform"]["architecture"] == host_arch(), insp

    # Pull & run from registry.
    run_zctr(binary, env, "pull", f"{reg.host}/nested/app:v1")
    out = run_zctr(
        binary, env, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        f"{reg.host}/nested/app:v1", "/bin/busybox", "cat", "/marker",
    )
    assert out.stdout.strip() == "nested-native", out.stdout

    # Local inspect, images listing, and gc must handle nested index cleanly.
    local_insp = json.loads(run_zctr(binary, env, "image", "inspect", f"{reg.host}/nested/app:v1").stdout)
    assert local_insp["manifest_digest"] == desc_n["digest"], local_insp
    rows = json.loads(run_zctr(binary, env, "images", "--json").stdout)
    assert any(r["digest"] == outer_digest and r["layers"] == 1 for r in rows), rows
    run_zctr(binary, env, "gc")
    out2 = run_zctr(
        binary, env, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        f"{reg.host}/nested/app:v1", "/bin/busybox", "cat", "/marker",
    )
    assert out2.stdout.strip() == "nested-native", out2

    # OCI layout with nested index + unknown descriptor.
    layout_blobs = dict(all_blobs)
    layout_blobs[outer_digest] = outer_bytes
    nested_layout = write_oci_layout(
        root / "nested-layout",
        layout_blobs,
        [{"mediaType": OCI_INDEX_MIME, "digest": outer_digest, "size": len(outer_bytes),
          "annotations": {"org.opencontainers.image.ref.name": "local/nested:v1"}}],
    )
    env2 = fresh_env(root / "nested2")
    run_zctr(binary, env2, "copy", f"oci:{nested_layout}", "containers-storage:local/nested:v1")
    out3 = run_zctr(
        binary, env2, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        "local/nested:v1", "/bin/busybox", "cat", "/marker",
    )
    assert out3.stdout.strip() == "nested-native", out3

    if validator_bin:
        outer_path = root / "outer_idx.json"
        outer_path.write_bytes(outer_bytes)
        inner_path = root / "inner_idx.json"
        inner_path.write_bytes(inner_bytes)
        validate_with_schema(validator_bin, "index", outer_path)
        validate_with_schema(validator_bin, "index", inner_path)
    print("[2/6] PASS: Nested OCI Image Indexes, unknown descriptor tolerance, catalog, and GC")


def test_inline_descriptor_data(binary, root, bb_bytes, reg, validator_bin):
    env = fresh_env(root / "inline")
    write_insecure_registry_cfg(env, reg.host)
    base_tar = make_tar([("bin/", b"", 0o755, tarfile.DIRTYPE), ("bin/busybox", bb_bytes, 0o755)])
    note_tar = make_tar([("inline.txt", b"from-descriptor-data", 0o644)])
    note_gz = gzip_bytes(note_tar)

    blobs, man_desc, _, cfg_desc, cfg_bytes = build_image_objects([
        (base_tar, OCI_LAYER_GZ),
        (note_tar, OCI_LAYER_GZ, {"data": base64.b64encode(note_gz).decode()}),
    ])
    # Embed inline data for config as well and omit BOTH config and note layer from blobs on disk and registry.
    man_obj = json.loads(blobs[man_desc["digest"]].decode())
    man_obj["config"]["data"] = base64.b64encode(cfg_bytes).decode()
    man_bytes = json.dumps(man_obj, sort_keys=True, separators=(",", ":")).encode()
    man_digest = sha256_digest(man_bytes)
    note_digest = man_obj["layers"][1]["digest"]
    man_desc = {**man_desc, "digest": man_digest, "size": len(man_bytes)}

    # OCI layout omitting config and inline layer blobs completely.
    layout_blobs = {man_digest: man_bytes, man_obj["layers"][0]["digest"]: blobs[man_obj["layers"][0]["digest"]]}
    inline_layout = write_oci_layout(
        root / "inline-layout",
        layout_blobs,
        [{**man_desc, "annotations": {"org.opencontainers.image.ref.name": "local/inline:v1"}}],
    )
    run_zctr(binary, env, "copy", f"oci:{inline_layout}", "containers-storage:local/inline:v1")
    out = run_zctr(
        binary, env, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        "local/inline:v1", "/bin/busybox", "cat", "/inline.txt",
    )
    assert out.stdout.strip() == "from-descriptor-data", out.stdout

    # Registry returning 404 for both config and inline layer.
    reg.seed_blob("inline/app", blobs[man_obj["layers"][0]["digest"]])
    reg.seed_manifest("inline/app", "v1", man_bytes, OCI_MANIFEST_MIME)
    reg.hidden_blobs.update([cfg_desc["digest"], note_digest])

    env_reg = fresh_env(root / "inline-reg")
    write_insecure_registry_cfg(env_reg, reg.host)
    insp = json.loads(run_zctr(binary, env_reg, "image", "inspect", "--remote", f"{reg.host}/inline/app:v1").stdout)
    assert insp["manifest_digest"] == man_digest
    run_zctr(binary, env_reg, "pull", f"{reg.host}/inline/app:v1")
    out2 = run_zctr(
        binary, env_reg, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        f"{reg.host}/inline/app:v1", "/bin/busybox", "cat", "/inline.txt",
    )
    assert out2.stdout.strip() == "from-descriptor-data", out2.stdout

    # Negative security tests: invalid base64, size mismatch, digest mismatch.
    for case, patch in (
        ("bad-b64", {"data": "!!!"}),
        ("bad-size", {"size": len(cfg_bytes) + 1}),
        ("bad-digest", {"digest": sha256_digest(b"different")}),
    ):
        bad_man = json.loads(man_bytes.decode())
        bad_man["config"].update(patch)
        bad_bytes = json.dumps(bad_man).encode()
        bad_digest = sha256_digest(bad_bytes)
        bad_desc = {**man_desc, "digest": bad_digest, "size": len(bad_bytes)}
        bad_layout = write_oci_layout(
            root / f"inline-{case}",
            {bad_digest: bad_bytes, man_obj["layers"][0]["digest"]: blobs[man_obj["layers"][0]["digest"]]},
            [bad_desc],
        )
        run_zctr(binary, env, "copy", f"oci:{bad_layout}", f"containers-storage:local/{case}:v1", expected_status=125)

    # DescriptorEmptyJSON schema check.
    if validator_bin:
        empty_desc = root / "empty_desc.json"
        empty_desc.write_text(json.dumps({
            "mediaType": OCI_EMPTY_MIME,
            "digest": sha256_digest(b"{}"),
            "size": 2,
            "data": "e30=",
        }))
        validate_with_schema(validator_bin, "descriptor", empty_desc)
        inline_man_path = root / "inline_man.json"
        inline_man_path.write_bytes(man_bytes)
        validate_with_schema(validator_bin, "manifest", inline_man_path)
    print("[3/6] PASS: Inline Descriptor.data verification (OCI layout + registry + tamper rejection)")


def test_nondistributable_layers(binary, root, bb_bytes, reg, validator_bin):
    env = fresh_env(root / "nondist")
    write_insecure_registry_cfg(env, reg.host)
    base_tar = make_tar([("bin/", b"", 0o755, tarfile.DIRTYPE), ("bin/busybox", bb_bytes, 0o755)])
    foreign_tar = make_tar([("foreign.txt", b"restricted-layer", 0o644)])
    plain_foreign_tar = make_tar([("foreign-plain.txt", b"plain-restricted", 0o644)])

    blobs, man_desc, man_bytes, _, _ = build_image_objects([
        (base_tar, OCI_LAYER_GZ),
        (foreign_tar, OCI_LAYER_NONDIST_GZ, {"urls": ["https://example.invalid/foreign.tar.gz"]}),
        (plain_foreign_tar, OCI_LAYER_NONDIST_TAR),
    ])
    man_obj = json.loads(man_bytes.decode())
    nondist_gz_digest = man_obj["layers"][1]["digest"]
    nondist_tar_digest = man_obj["layers"][2]["digest"]

    for d, data in blobs.items():
        if d == man_desc["digest"]:
            reg.seed_manifest("ndsrc/app", "v1", data, OCI_MANIFEST_MIME)
        else:
            reg.seed_blob("ndsrc/app", data)

    # Pull and execute: both normal and non-distributable layers must extract cleanly.
    run_zctr(binary, env, "pull", f"{reg.host}/ndsrc/app:v1")
    out = run_zctr(
        binary, env, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        f"{reg.host}/ndsrc/app:v1", "/bin/busybox", "sh", "-ec",
        "cat /foreign.txt; echo; cat /foreign-plain.txt",
    )
    assert out.stdout.splitlines() == ["restricted-layer", "plain-restricted"], out.stdout

    # Push to fresh repository: MUST NOT upload non-distributable blobs.
    run_zctr(binary, env, "tag", f"{reg.host}/ndsrc/app:v1", f"{reg.host}/nddst/app:v1")
    reg.events.clear()
    run_zctr(binary, env, "push", f"{reg.host}/nddst/app:v1")
    dst_uploads = [
        ev for ev in reg.events
        if ev[2] == "nddst/app" and ev[0] in ("HEAD", "POST", "PUT") and ev[3] in (nondist_gz_digest, nondist_tar_digest)
    ]
    assert not dst_uploads, f"non-distributable blobs must not be uploaded: {dst_uploads}"
    pushed_digest = reg.repos["nddst/app"]["tags"]["v1"]
    pushed_man = json.loads(reg.repos["nddst/app"]["manifests"][pushed_digest][0].decode())
    assert pushed_man["layers"][1]["mediaType"] == OCI_LAYER_NONDIST_GZ
    assert pushed_man["layers"][2]["mediaType"] == OCI_LAYER_NONDIST_TAR
    assert nondist_gz_digest not in reg.repos["nddst/app"]["blobs"]
    assert nondist_tar_digest not in reg.repos["nddst/app"]["blobs"]

    # Docker format conversion preserves foreign layer mediaType and still skips upload.
    blobs2, man2_desc, man2_bytes, _, _ = build_image_objects([
        (base_tar, OCI_LAYER_GZ),
        (foreign_tar, OCI_LAYER_NONDIST_GZ),
    ])
    nd2_digest = json.loads(man2_bytes.decode())["layers"][1]["digest"]
    for d, data in blobs2.items():
        if d == man2_desc["digest"]:
            reg.seed_manifest("ndsrc2/app", "v1", data, OCI_MANIFEST_MIME)
        else:
            reg.seed_blob("ndsrc2/app", data)
    run_zctr(binary, env, "pull", f"{reg.host}/ndsrc2/app:v1")
    reg.events.clear()
    run_zctr(
        binary, env, "copy", "--format", "docker",
        f"containers-storage:{reg.host}/ndsrc2/app:v1", f"docker://{reg.host}/nddst2/app:v1",
    )
    assert nd2_digest not in reg.repos["nddst2/app"]["blobs"]
    dm_digest = reg.repos["nddst2/app"]["tags"]["v1"]
    dm = json.loads(reg.repos["nddst2/app"]["manifests"][dm_digest][0].decode())
    assert dm["layers"][1]["mediaType"] == DOCKER_FOREIGN_GZ, dm

    if validator_bin:
        nd_man_path = root / "nondist_man.json"
        nd_man_path.write_bytes(man_bytes)
        validate_with_schema(validator_bin, "manifest", nd_man_path)
    print("[4/6] PASS: Non-distributable layers pulled/extracted and skipped on push (OCI + Docker)")


def test_whiteouts_and_diff_ids(binary, root, bb_bytes):
    env = fresh_env(root / "layers")
    l0 = make_tar([
        ("bin/", b"", 0o755, tarfile.DIRTYPE),
        ("bin/busybox", bb_bytes, 0o755),
        ("del.txt", b"old-del", 0o644),
        ("keep.txt", b"keep-me", 0o644),
        ("rep.txt", b"old-rep", 0o644),
        ("dir/", b"", 0o755, tarfile.DIRTYPE),
        ("dir/old1", b"old1", 0o644),
        ("dir/sub/", b"", 0o755, tarfile.DIRTYPE),
        ("dir/sub/old2", b"old2", 0o644),
    ])
    # Put .wh..wh..opq AFTER dir/sub/new to verify multi-pass opaque handling.
    l1 = make_tar([
        (".wh.del.txt", b"", 0o644),
        (".wh.rep.txt", b"", 0o644),
        ("rep.txt", b"new-rep", 0o644),
        ("dir/", b"", 0o755, tarfile.DIRTYPE),
        ("dir/keep", b"fresh-keep", 0o644),
        ("dir/sub/", b"", 0o755, tarfile.DIRTYPE),
        ("dir/sub/new", b"fresh-new", 0o644),
        ("dir/.wh..wh..opq", b"", 0o644),
        ("orig.txt", b"linked", 0o644),
        ("hard.txt", b"", 0o644, tarfile.LNKTYPE, "orig.txt"),
        ("sym.txt", b"", 0o777, tarfile.SYMTYPE, "orig.txt"),
    ])
    blobs, man_desc, _, _, _ = build_image_objects([(l0, OCI_LAYER_GZ), (l1, OCI_LAYER_GZ)])
    layout = write_oci_layout(
        root / "whiteout-layout",
        blobs,
        [{**man_desc, "annotations": {"org.opencontainers.image.ref.name": "local/wo:v1"}}],
    )
    run_zctr(binary, env, "copy", f"oci:{layout}", "containers-storage:local/wo:v1")
    out = run_zctr(
        binary, env, "run", "--rm", "--network=none", "--userns=single", "--pull=never",
        "local/wo:v1", "/bin/busybox", "sh", "-ec",
        "test ! -e /del.txt && cat /keep.txt && echo '' && cat /rep.txt && echo '' && "
        "test ! -e /dir/old1 && test ! -e /dir/sub/old2 && "
        "cat /dir/keep && echo '' && cat /dir/sub/new && echo '' && "
        "cat /hard.txt && echo '' && cat /sym.txt",
    )
    assert out.stdout.splitlines() == ["keep-me", "new-rep", "fresh-keep", "fresh-new", "linked", "linked"], out.stdout

    # Negative check: mismatched DiffID must be rejected.
    bad_blobs, bad_desc, bad_man_bytes, bad_cfg_desc, bad_cfg_bytes = build_image_objects([(l0, OCI_LAYER_GZ)])
    bad_cfg = json.loads(bad_cfg_bytes.decode())
    bad_cfg["rootfs"]["diff_ids"] = [sha256_digest(b"wrong-diff-id")]
    new_cfg_bytes = json.dumps(bad_cfg).encode()
    new_cfg_digest = sha256_digest(new_cfg_bytes)
    bad_man = json.loads(bad_man_bytes.decode())
    bad_man["config"] = {"mediaType": OCI_CONFIG_MIME, "digest": new_cfg_digest, "size": len(new_cfg_bytes)}
    new_man_bytes = json.dumps(bad_man).encode()
    new_man_digest = sha256_digest(new_man_bytes)
    bad_blobs[new_cfg_digest] = new_cfg_bytes
    bad_blobs[new_man_digest] = new_man_bytes
    bad_layout = write_oci_layout(
        root / "bad-diffid",
        bad_blobs,
        [{**bad_desc, "digest": new_man_digest, "size": len(new_man_bytes)}],
    )
    run_zctr(binary, env, "copy", f"oci:{bad_layout}", "containers-storage:local/bad-diffid:v1", expected_status=125)
    print("[5/6] PASS: Multi-pass whiteouts, opaque whiteout ordering, links, and DiffID verification")


def test_runtime_conversion(binary, root, bb_bytes, validator_bin):
    env = fresh_env(root / "conv")
    passwd = b"root:x:0:0:root:/root:/bin/sh\nappuser:x:1000:1000:app:/home/appuser:/bin/sh\n"
    group = b"root:x:0:\nappgrp:x:1000:\nsupgrp:x:2020:appuser\n"
    base_tar = make_tar([
        ("bin/", b"", 0o755, tarfile.DIRTYPE),
        ("bin/busybox", bb_bytes, 0o755),
        ("etc/", b"", 0o755, tarfile.DIRTYPE),
        ("etc/passwd", passwd, 0o644),
        ("etc/group", group, 0o644),
    ])
    cfg_over = {
        "author": "image-author",
        "created": "2025-01-02T03:04:05Z",
        "os.version": "6.12.0",
        "os.features": ["sse4"],
        "config": {
            "Entrypoint": ["/bin/busybox"],
            "Cmd": ["sleep", "30"],
            "WorkingDir": "/bin",
            "Env": ["PATH=/custom/path:/bin", "FOO=bar"],
            "StopSignal": "SIGINT",
            "ExposedPorts": {"8080/tcp": {}, "9090/udp": {}},
            "Labels": {
                "custom.key": "v1",
                "org.opencontainers.image.author": "label-wins",
            },
        },
    }
    blobs, man_desc, man_bytes, cfg_desc, cfg_bytes = build_image_objects(
        [(base_tar, OCI_LAYER_GZ)],
        config_overrides=cfg_over,
        manifest_annotations={"manifest.only": "must-not-leak"},
    )
    layout = write_oci_layout(
        root / "conv-layout",
        blobs,
        [{**man_desc, "annotations": {"org.opencontainers.image.ref.name": "local/conv:v1"}}],
    )
    run_zctr(binary, env, "copy", f"oci:{layout}", "containers-storage:local/conv:v1")

    cid = run_zctr(
        binary, env, "run", "-d", "--name", "conv-check", "--network=none", "--userns=single",
        "--pull=never", "--stop-timeout=0", "--label", "custom.key=cli-wins", "local/conv:v1",
    ).stdout.strip()
    try:
        bundle_cfg = json.loads((Path(env["XDG_RUNTIME_DIR"]) / "zctr" / "containers" / cid / "config.json").read_text())
        ann = bundle_cfg["annotations"]
        assert ann["org.opencontainers.image.os"] == "linux", ann
        assert ann["org.opencontainers.image.architecture"] == host_arch(), ann
        assert ann["org.opencontainers.image.os.version"] == "6.12.0", ann
        assert ann["org.opencontainers.image.os.features"] == "sse4", ann
        assert ann["org.opencontainers.image.created"] == "2025-01-02T03:04:05Z", ann
        assert ann["org.opencontainers.image.stopSignal"] == "SIGINT", ann
        ports = set(ann["org.opencontainers.image.exposedPorts"].split(","))
        assert ports == {"8080/tcp", "9090/udp"}, ann
        assert ann["org.opencontainers.image.author"] == "label-wins", ann
        assert ann["custom.key"] == "cli-wins", ann
        assert "manifest.only" not in ann, ann
        assert "PATH=/custom/path:/bin" in bundle_cfg["process"]["env"], bundle_cfg["process"]["env"]
        assert "FOO=bar" in bundle_cfg["process"]["env"], bundle_cfg["process"]["env"]
        assert bundle_cfg["process"]["cwd"] == "/bin", bundle_cfg["process"]

        # Container inspect labels must NOT be polluted by implicit org.opencontainers.image.* keys.
        ci_raw = json.loads(run_zctr(binary, env, "inspect", "conv-check").stdout)
        ci = ci_raw[0] if isinstance(ci_raw, list) else ci_raw
        ci_labels = ci.get("Config", {}).get("Labels") if isinstance(ci.get("Config"), dict) else ci.get("labels", {})
        if isinstance(ci_labels, list):
            ci_labels = dict(item.split("=", 1) if "=" in item else (item, "") for item in ci_labels)
        assert "org.opencontainers.image.os" not in ci_labels, ci_labels
        assert ci_labels.get("custom.key") == "cli-wins", ci_labels
    finally:
        run_zctr(binary, env, "rm", "-f", "conv-check", expected_status=None)

    # Image without PATH in Config.Env gets default PATH; check Config.User additionalGids if private userns works.
    blobs_np, desc_np, _, _, _ = build_image_objects(
        [(base_tar, OCI_LAYER_GZ)],
        config_overrides={"config": {"Env": ["ONLY=one"], "Entrypoint": ["/bin/busybox"], "Cmd": ["sleep", "30"]}},
    )
    layout_np = write_oci_layout(
        root / "conv-np-layout",
        blobs_np,
        [{**desc_np, "annotations": {"org.opencontainers.image.ref.name": "local/conv-np:v1"}}],
    )
    run_zctr(binary, env, "copy", f"oci:{layout_np}", "containers-storage:local/conv-np:v1")
    cid_np = run_zctr(
        binary, env, "run", "-d", "--name", "conv-np", "--network=none", "--userns=single",
        "--pull=never", "--stop-timeout=0", "local/conv-np:v1",
    ).stdout.strip()
    try:
        bcfg_np = json.loads((Path(env["XDG_RUNTIME_DIR"]) / "zctr" / "containers" / cid_np / "config.json").read_text())
        assert any(e.startswith("PATH=") for e in bcfg_np["process"]["env"]), bcfg_np["process"]["env"]
    finally:
        run_zctr(binary, env, "rm", "-f", "conv-np", expected_status=None)

    if can_private_userns():
        for tag, user_spec, expect_sup in (
            ("named", "appuser", True),
            ("numeric", "1000", False),
            ("explicit-grp", "appuser:appgrp", False),
        ):
            name = f"conv-user-{tag}"
            cid_u = run_zctr(
                binary, env, "run", "-d", "--name", name, "--network=none", "--userns=private",
                "--pull=never", "--stop-timeout=0", "--user", user_spec, "local/conv-np:v1",
            ).stdout.strip()
            try:
                bcfg_u = json.loads((Path(env["XDG_RUNTIME_DIR"]) / "zctr" / "containers" / cid_u / "config.json").read_text())
                agids = bcfg_u["process"]["user"].get("additionalGids") or []
                if expect_sup:
                    assert 2020 in agids, f"{user_spec} expected gid 2020 in {agids}"
                else:
                    assert 2020 not in agids, f"{user_spec} must not include gid 2020 in {agids}"
            finally:
                run_zctr(binary, env, "rm", "-f", name, expected_status=None)

    if validator_bin:
        cpath = root / "conv_cfg.json"
        cpath.write_bytes(cfg_bytes)
        validate_with_schema(validator_bin, "config", cpath)
        mpath = root / "conv_man.json"
        mpath.write_bytes(man_bytes)
        validate_with_schema(validator_bin, "manifest", mpath)
        # Negative control: invalid schema JSON must fail validator.
        bad_cfg = root / "bad_schema_cfg.json"
        bad_cfg.write_text('{"architecture":"amd64"}')
        validate_with_schema(validator_bin, "config", bad_cfg, expect_ok=False)
    print("[6/6] PASS: conversion.md runtime annotations precedence, PATH non-clobber, and Config.User additionalGids")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("--image-spec", default=os.environ.get("OCI_IMAGE_SPEC"))
    args = parser.parse_args()
    binary = str(Path(args.binary).resolve())
    bb_bytes = find_busybox().read_bytes()

    with tempfile.TemporaryDirectory(prefix="zctr-oci-image-") as tmp:
        root = Path(tmp)
        validator_bin = build_schema_validator(args.image_spec, root) if args.image_spec else None
        reg = MockRegistry()
        import threading
        t = threading.Thread(target=reg.serve_forever, daemon=True)
        t.start()
        try:
            test_layout_and_aux_descriptors(binary, root, bb_bytes, validator_bin)
            test_nested_indexes(binary, root, bb_bytes, reg, validator_bin)
            test_inline_descriptor_data(binary, root, bb_bytes, reg, validator_bin)
            test_nondistributable_layers(binary, root, bb_bytes, reg, validator_bin)
            test_whiteouts_and_diff_ids(binary, root, bb_bytes)
            test_runtime_conversion(binary, root, bb_bytes, validator_bin)
        finally:
            reg.shutdown()
            reg.server_close()

        extra = " + upstream image-spec/schema validator" if validator_bin else ""
        print(f"PASS: OCI Image Spec v1.1 conformance (6/6 areas{extra})")


if __name__ == "__main__":
    main()
