"""OCI Distribution Spec v1.1 conformance suite for zctr.

Runs a self-contained stdlib OCI Distribution v1.1 reference registry on
loopback covering endpoints end-1..end-14, sha256/sha512, redirects, offloaded
blob uploads, chunked PATCH uploads with OCI-Chunk-Min-Length and DELETE cancel,
cross-repo blob mount, quoted multi-scope Bearer auth, Warning: 299 reporting,
manifest Content-Type validation, tags/list pagination, Referrers API with
OCI-Subject and OCI-Filters-Applied, and legacy Referrers Tag Schema fallback.

Usage:
    python3 tests/oci_distribution.py zig-out/bin/zctr
    python3 tests/oci_distribution.py zig-out/bin/zctr --distribution-spec /path/to/distribution-spec
"""
import argparse
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import urllib.parse

OCI_INDEX_MIME = "application/vnd.oci.image.index.v1+json"
OCI_MANIFEST_MIME = "application/vnd.oci.image.manifest.v1+json"
OCI_EMPTY_MIME = "application/vnd.oci.empty.v1+json"
TAG_RE = re.compile(r"^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$")
DIGEST_RE = re.compile(r"^[a-z0-9]+([+._-][a-z0-9]+)*:[a-zA-Z0-9=_-]+$")


def compute_digest(alg, data):
    if alg == "sha256":
        return "sha256:" + hashlib.sha256(data).hexdigest()
    if alg == "sha512":
        return "sha512:" + hashlib.sha512(data).hexdigest()
    return None


def referrers_tag(digest):
    alg, enc = digest.split(":", 1)
    tag = f"{alg[:32]}-{enc[:64]}"
    return re.sub(r"[^a-zA-Z0-9._-]", "-", tag)


def oci_error(code, message=""):
    return json.dumps({"errors": [{"code": code, "message": message}]}).encode()


def parse_range(raw):
    m = re.match(r"^(\d+)-(\d+)$", (raw or "").strip())
    if not m:
        return None
    start, end = int(m.group(1)), int(m.group(2))
    return (start, end) if end >= start else None


class OffloadServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, addr, registry_server):
        super().__init__(addr, OffloadHandler)
        self.registry = registry_server
        self.seen_auth = []


class OffloadHandler(BaseHTTPRequestHandler):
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
        te = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in te:
            out = bytearray()
            while True:
                line = self.rfile.readline().strip()
                if not line:
                    break
                size = int(line.split(b";", 1)[0], 16)
                if size == 0:
                    while True:
                        trailer = self.rfile.readline()
                        if trailer in (b"\r\n", b"\n", b""):
                            break
                    break
                out.extend(self.rfile.read(size))
                self.rfile.read(2)  # trailing CRLF
            return bytes(out)
        n = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(n) if n else b""

    def do_GET(self):
        self.server.seen_auth.append(self.headers.get("Authorization"))
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path.startswith("/blob/"):
            digest = parsed.path.removeprefix("/blob/")
            for store in self.server.registry.repos.values():
                if digest in store["blobs"]:
                    return self._reply(200, store["blobs"][digest], {"Docker-Content-Digest": digest})
            return self._reply(404)
        if parsed.path.startswith("/tags/"):
            token = parsed.path.removeprefix("/tags/")
            rec = self.server.registry.redirect_bodies.get(token)
            if rec is None:
                return self._reply(404)
            body, extra_hdrs = rec
            return self._reply(200, body, extra_hdrs)
        self._reply(404)

    def do_PUT(self):
        self.server.seen_auth.append(self.headers.get("Authorization"))
        parsed = urllib.parse.urlsplit(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        uid = parsed.path.rsplit("/", 1)[-1]
        upload = self.server.registry.uploads.pop(uid, None)
        if not upload:
            return self._reply(404, oci_error("BLOB_UPLOAD_UNKNOWN"))
        data = bytes(upload["buf"]) + self._read_body()
        digest = qs.get("digest", [""])[0]
        alg = digest.split(":", 1)[0] if ":" in digest else ""
        actual = compute_digest(alg, data)
        if not actual or actual != digest:
            return self._reply(400, oci_error("DIGEST_INVALID"))
        repo = upload["repo"]
        self.server.registry.repo(repo)["blobs"][digest] = data
        self.server.registry.blob_puts += 1
        loc = f"http://{self.server.registry.addr}/v2/{repo}/blobs/{digest}"
        self._reply(201, b"", {"Location": loc, "Docker-Content-Digest": digest})


class RegistryServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, addr, legacy_no_referrers=False):
        super().__init__(addr, RegistryHandler)
        self.addr = f"{addr[0]}:{self.server_port}"
        self.repos = {}
        self.uploads = {}
        self.redirect_bodies = {}
        self.seq = 0
        self.legacy_no_referrers = legacy_no_referrers
        self.offload = None
        self.chunk_min = None
        self.fail_patch = False
        self.canceled_uploads = []
        self.mount_requests = []
        self.mount_reject_fallback = False
        self.blob_puts = 0
        self.post_content_types = []
        self.warnings = []
        self.content_type_suffix = ""
        self.bad_content_type = False
        self.tags_page_size = None
        self.tags_redirect = False
        self.blob_redirect = False
        self.referrers_page_size = None
        self.omit_filters_applied = False
        self.require_auth = False
        self.auth_tokens = {}  # token -> set of scopes
        self.token_seq = 0
        self.token_requests = []
        self.delete_mode = None  # None, "400", "405"
        self.redirect_auth_seen = []

    def repo(self, name):
        return self.repos.setdefault(name, {"blobs": {}, "manifests": {}, "tags": {}})

    def find_blob(self, digest, from_repo=None):
        if from_repo:
            r = self.repos.get(from_repo)
            return r["blobs"].get(digest) if r else None
        for r in self.repos.values():
            if digest in r["blobs"]:
                return r["blobs"][digest]
        return None


class RegistryHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def _reply(self, status, body=b"", headers=None):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            if isinstance(v, list):
                for item in v:
                    self.send_header(k, item)
            else:
                self.send_header(k, v)
        for w in self.server.warnings:
            self.send_header("Warning", w)
        self.end_headers()
        if self.command != "HEAD" and body:
            self.wfile.write(body)

    def _read_body(self):
        te = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in te:
            out = bytearray()
            while True:
                line = self.rfile.readline().strip()
                if not line:
                    break
                size = int(line.split(b";", 1)[0], 16)
                if size == 0:
                    while True:
                        trailer = self.rfile.readline()
                        if trailer in (b"\r\n", b"\n", b""):
                            break
                    break
                out.extend(self.rfile.read(size))
                self.rfile.read(2)  # trailing CRLF
            return bytes(out)
        n = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(n) if n else b""

    def _split_v2(self):
        parsed = urllib.parse.urlsplit(self.path)
        raw = urllib.parse.unquote(parsed.path)
        qs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        if raw == "/v2/":
            return "", "ping", "", qs
        if not raw.startswith("/v2/"):
            return "", "", "", qs
        rest = raw.removeprefix("/v2/")
        for marker in ("/manifests/", "/blobs/uploads/", "/blobs/", "/referrers/"):
            if marker in rest:
                repo, tail = rest.split(marker, 1)
                return repo, marker.strip("/"), tail, qs
        if rest.endswith("/tags/list"):
            return rest.removesuffix("/tags/list"), "tags", "", qs
        return "", "", "", qs

    def _check_auth(self, repo, kind):
        if not self.server.require_auth:
            return True
        needed = "pull,push" if self.command in ("POST", "PUT", "PATCH") else ("pull,push,delete" if self.command == "DELETE" else "pull")
        auth = self.headers.get("Authorization") or ""
        if auth.startswith("Bearer "):
            tok = auth.removeprefix("Bearer ")
            granted = self.server.auth_tokens.get(tok, "")
            if needed in granted:
                return True
        # Intentionally put quoted scope (with comma) BEFORE realm to exercise quoted parser.
        chal = (
            f'Bearer scope="repository:{repo or "x"}:{needed}",'
            f'realm="http://{self.server.addr}/token",service="oci-test"'
        )
        self._reply(401, oci_error("UNAUTHORIZED"), {"WWW-Authenticate": chal})
        return False

    def _collect_referrers(self, store, subject_digest):
        if not store:
            return []
        by_digest = {}
        for d, (mime, raw) in store["manifests"].items():
            try:
                doc = json.loads(raw)
            except Exception:
                continue
            subj = doc.get("subject")
            if isinstance(subj, dict) and subj.get("digest") == subject_digest:
                entry = {"mediaType": mime, "size": len(raw), "digest": d}
                art = doc.get("artifactType")
                if not art and mime == OCI_MANIFEST_MIME:
                    cfg = doc.get("config") or {}
                    art = cfg.get("mediaType")
                if art:
                    entry["artifactType"] = art
                if doc.get("annotations"):
                    entry["annotations"] = doc["annotations"]
                by_digest[d] = entry
        # Also include descriptors stored via the Referrers Tag Schema (spec upgrade procedure).
        rtag = referrers_tag(subject_digest)
        rdig = store["tags"].get(rtag)
        if rdig and rdig in store["manifests"]:
            _, raw = store["manifests"][rdig]
            try:
                idx = json.loads(raw)
                for m in idx.get("manifests") or []:
                    d = m.get("digest")
                    if d and d not in by_digest:
                        by_digest[d] = m
            except Exception:
                pass
        return list(by_digest.values())

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path == "/token":
            self.server.token_requests.append(parsed.query)
            qs = urllib.parse.parse_qs(parsed.query)
            self.server.token_seq += 1
            tok = f"oci-tok-{self.server.token_seq}"
            self.server.auth_tokens[tok] = " ".join(qs.get("scope", []))
            return self._reply(
                200,
                json.dumps({"token": tok}).encode(),
                {"Content-Type": "application/json"},
            )
        repo, kind, tail, qs = self._split_v2()
        if not self._check_auth(repo, kind):
            return
        if kind == "ping":
            return self._reply(200, b"{}", {"Docker-Distribution-API-Version": "registry/2.0"})
        if kind == "blobs/uploads":
            up = self.server.uploads.get(tail)
            if not up:
                return self._reply(404, oci_error("BLOB_UPLOAD_UNKNOWN"))
            end = len(up["buf"]) - 1 if up["buf"] else 0
            hdrs = {"Location": f"http://{self.server.addr}/v2/{repo}/blobs/uploads/{tail}"}
            if up["buf"]:
                hdrs["Range"] = f"0-{end}"
            else:
                hdrs["Range"] = "0-0"
            return self._reply(204, b"", hdrs)
        store = self.server.repos.get(repo)
        if kind == "tags":
            tags = sorted(store["tags"].keys()) if store else []
            last = qs.get("last", [""])[0]
            if last:
                tags = [t for t in tags if t > last]
            if "n" in qs and qs["n"][0] != "":
                n = int(qs["n"][0])
                if n == 0:
                    return self._reply(
                        200,
                        json.dumps({"name": repo, "tags": []}).encode(),
                        {"Content-Type": "application/json"},
                    )
                page = tags[:n]
                more = len(tags) > n
            elif self.server.tags_page_size:
                n = self.server.tags_page_size
                page = tags[:n]
                more = len(tags) > n
            else:
                page = tags
                more = False
            body = json.dumps({"name": repo, "tags": page}).encode()
            hdrs = {"Content-Type": "application/json"}
            if more and page:
                hdrs["Link"] = f'</v2/{repo}/tags/list?n={n}&last={urllib.parse.quote(page[-1])}>; rel="next"'
            if self.server.tags_redirect and self.server.offload and not last:
                self.server.redirect_bodies["t1"] = (body, hdrs)
                return self._reply(307, b"", {"Location": f"http://127.0.0.1:{self.server.offload.server_port}/tags/t1"})
            return self._reply(200, body, hdrs)
        if kind == "referrers":
            if self.server.legacy_no_referrers:
                return self._reply(404, oci_error("UNSUPPORTED"))
            if not DIGEST_RE.match(tail):
                return self._reply(400, oci_error("DIGEST_INVALID"))
            refs = self._collect_referrers(store, tail)
            hdrs = {"Content-Type": OCI_INDEX_MIME}
            art_filter = qs.get("artifactType", [""])[0]
            if art_filter and not self.server.omit_filters_applied:
                refs = [r for r in refs if r.get("artifactType") == art_filter]
                hdrs["OCI-Filters-Applied"] = "artifactType"
            offset = int(qs.get("offset", ["0"])[0])
            page_size = self.server.referrers_page_size
            if page_size:
                page = refs[offset : offset + page_size]
                if offset + page_size < len(refs):
                    q = f"offset={offset + page_size}"
                    if art_filter:
                        q = f"artifactType={urllib.parse.quote(art_filter)}&{q}"
                    hdrs["Link"] = f'</v2/{repo}/referrers/{tail}?{q}>; rel="next"'
            else:
                page = refs
            body = json.dumps({
                "schemaVersion": 2,
                "mediaType": OCI_INDEX_MIME,
                "manifests": page,
            }).encode()
            return self._reply(200, body, hdrs)
        if not store:
            return self._reply(404, oci_error("NAME_UNKNOWN"))
        if kind == "blobs":
            data = store["blobs"].get(tail)
            if data is None:
                return self._reply(404, oci_error("BLOB_UNKNOWN"))
            if self.server.blob_redirect and self.server.offload and self.command == "GET":
                return self._reply(
                    307,
                    b"",
                    {"Location": f"http://127.0.0.1:{self.server.offload.server_port}/blob/{tail}"},
                )
            hdrs = {"Docker-Content-Digest": tail}
            if self.command == "HEAD":
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Docker-Content-Digest", tail)
                for w in self.server.warnings:
                    self.send_header("Warning", w)
                self.end_headers()
                return
            rng = self.headers.get("Range")
            if rng and rng.startswith("bytes="):
                spec = rng.removeprefix("bytes=").split(",", 1)[0].strip()
                s, e = spec.split("-", 1)
                if s == "":
                    suffix = int(e)
                    start = max(0, len(data) - suffix)
                    end = len(data) - 1
                else:
                    start = int(s)
                    end = int(e) if e else len(data) - 1
                    if end >= len(data):
                        end = len(data) - 1
                if start >= len(data) or end < start:
                    return self._reply(416)
                return self._reply(
                    206,
                    data[start : end + 1],
                    {
                        "Content-Range": f"bytes {start}-{end}/{len(data)}",
                        "Docker-Content-Digest": tail,
                    },
                )
            return self._reply(200, data, hdrs)
        if kind == "manifests":
            digest = store["tags"].get(tail, tail)
            rec = store["manifests"].get(digest)
            if not rec:
                return self._reply(404, oci_error("MANIFEST_UNKNOWN"))
            mime, body = rec
            if self.server.bad_content_type:
                ct = "application/vnd.docker.distribution.manifest.v2+json"
            else:
                ct = mime + self.server.content_type_suffix
            if self.command == "HEAD":
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Content-Type", ct)
                self.send_header("Docker-Content-Digest", digest)
                for w in self.server.warnings:
                    self.send_header("Warning", w)
                self.end_headers()
                return
            return self._reply(200, body, {"Content-Type": ct, "Docker-Content-Digest": digest})
        self._reply(404)

    def do_POST(self):
        repo, kind, tail, qs = self._split_v2()
        if not self._check_auth(repo, kind):
            return
        if kind != "blobs/uploads" or tail != "":
            return self._reply(404)
        self.server.post_content_types.append(self.headers.get("Content-Type"))
        store = self.server.repo(repo)
        # Cross-repo / anonymous mount (end-11)
        if "mount" in qs and qs["mount"][0]:
            digest = qs["mount"][0]
            src_repo = qs.get("from", [""])[0] or None
            self.server.mount_requests.append((repo, digest, src_repo))
            blob = None if self.server.mount_reject_fallback else self.server.find_blob(digest, src_repo)
            if blob is not None:
                store["blobs"][digest] = blob
                loc = f"http://{self.server.addr}/v2/{repo}/blobs/{digest}"
                return self._reply(201, b"", {"Location": loc, "Docker-Content-Digest": digest})
        # Single-POST monolithic upload (end-4b)
        if "digest" in qs and qs["digest"][0]:
            data = self._read_body()
            digest = qs["digest"][0]
            alg = digest.split(":", 1)[0] if ":" in digest else ""
            actual = compute_digest(alg, data)
            if not actual or actual != digest:
                return self._reply(400, oci_error("DIGEST_INVALID"))
            store["blobs"][digest] = data
            loc = f"http://{self.server.addr}/v2/{repo}/blobs/{digest}"
            return self._reply(201, b"", {"Location": loc, "Docker-Content-Digest": digest})
        # Start session (end-4a / end-4c)
        self.server.seq += 1
        uid = str(self.server.seq)
        alg = qs.get("digest-algorithm", ["sha256"])[0]
        self.server.uploads[uid] = {"repo": repo, "buf": bytearray(), "alg": alg}
        if self.server.offload:
            loc = f"http://127.0.0.1:{self.server.offload.server_port}/upload/{uid}?sig=1"
        else:
            loc = f"http://{self.server.addr}/v2/{repo}/blobs/uploads/{uid}"
        hdrs = {"Location": loc}
        if self.server.chunk_min is not None:
            hdrs["OCI-Chunk-Min-Length"] = str(self.server.chunk_min)
        self._reply(202, b"", hdrs)

    def do_PATCH(self):
        repo, kind, uid, _ = self._split_v2()
        if not self._check_auth(repo, kind):
            return
        if kind != "blobs/uploads" or uid not in self.server.uploads:
            return self._reply(404, oci_error("BLOB_UPLOAD_UNKNOWN"))
        if self.server.fail_patch:
            return self._reply(500, oci_error("UNKNOWN", "injected patch failure"))
        up = self.server.uploads[uid]
        rng = parse_range(self.headers.get("Content-Range"))
        chunk = self._read_body()
        if rng is not None:
            start, end = rng
            if start != len(up["buf"]) or end - start + 1 != len(chunk):
                return self._reply(416, oci_error("BLOB_UPLOAD_INVALID"))
        up["buf"].extend(chunk)
        new_end = len(up["buf"]) - 1 if up["buf"] else 0
        self._reply(202, b"", {
            "Location": f"http://{self.server.addr}/v2/{repo}/blobs/uploads/{uid}",
            "Range": f"0-{new_end}",
        })

    def do_PUT(self):
        repo, kind, tail, qs = self._split_v2()
        if not self._check_auth(repo, kind):
            return
        store = self.server.repo(repo)
        if kind == "blobs/uploads":
            up = self.server.uploads.get(tail)
            if not up:
                return self._reply(404, oci_error("BLOB_UPLOAD_UNKNOWN"))
            chunk = self._read_body()
            rng = parse_range(self.headers.get("Content-Range"))
            if rng is not None:
                start, end = rng
                if start != len(up["buf"]) or end - start + 1 != len(chunk):
                    return self._reply(416, oci_error("BLOB_UPLOAD_INVALID"))
            digest = qs.get("digest", [""])[0]
            alg = digest.split(":", 1)[0] if ":" in digest else ""
            data = bytes(up["buf"]) + chunk
            actual = compute_digest(alg, data)
            if not actual or actual != digest:
                return self._reply(400, oci_error("DIGEST_INVALID"))
            self.server.uploads.pop(tail, None)
            store["blobs"][digest] = data
            self.server.blob_puts += 1
            loc = f"http://{self.server.addr}/v2/{repo}/blobs/{digest}"
            return self._reply(201, b"", {"Location": loc, "Docker-Content-Digest": digest})
        if kind == "manifests":
            body = self._read_body()
            if len(body) > 4 * 1024 * 1024:
                return self._reply(413, oci_error("MANIFEST_INVALID"))
            try:
                doc = json.loads(body)
            except Exception:
                return self._reply(400, oci_error("MANIFEST_INVALID"))
            ct = (self.headers.get("Content-Type") or OCI_MANIFEST_MIME).split(";", 1)[0].strip()
            alg = tail.split(":", 1)[0] if ":" in tail and tail.startswith(("sha256:", "sha512:")) else "sha256"
            digest = compute_digest(alg, body)
            if tail.startswith(("sha256:", "sha512:")) and tail != digest:
                return self._reply(400, oci_error("DIGEST_INVALID"))
            store["manifests"][digest] = (ct, body)
            hdrs = {
                "Location": f"http://{self.server.addr}/v2/{repo}/manifests/{digest}",
                "Docker-Content-Digest": digest,
            }
            if not tail.startswith(("sha256:", "sha512:")):
                if not TAG_RE.match(tail):
                    return self._reply(400, oci_error("TAG_INVALID"))
                store["tags"][tail] = digest
            else:
                tags = qs.get("tag", [])
                if tags:
                    accepted = []
                    for t in tags:
                        if TAG_RE.match(t):
                            store["tags"][t] = digest
                            accepted.append(t)
                    if accepted:
                        hdrs["OCI-Tag"] = accepted
            if not self.server.legacy_no_referrers and isinstance(doc.get("subject"), dict):
                sd = doc["subject"].get("digest", "")
                if sd:
                    hdrs["OCI-Subject"] = sd
            return self._reply(201, b"", hdrs)
        self._reply(404)

    def do_DELETE(self):
        repo, kind, tail, _ = self._split_v2()
        if not self._check_auth(repo, kind):
            return
        if kind == "blobs/uploads":
            if tail not in self.server.uploads:
                return self._reply(404, oci_error("BLOB_UPLOAD_UNKNOWN"))
            self.server.uploads.pop(tail, None)
            self.server.canceled_uploads.append(tail)
            return self._reply(204)
        if self.server.delete_mode in ("400", "405"):
            return self._reply(int(self.server.delete_mode), oci_error("UNSUPPORTED"))
        store = self.server.repos.get(repo)
        if kind == "referrers":
            if self.server.legacy_no_referrers:
                return self._reply(404, oci_error("UNSUPPORTED"))
            if not DIGEST_RE.match(tail):
                return self._reply(400, oci_error("DIGEST_INVALID"))
            refs = self._collect_referrers(store, tail)
            hdrs = {"Content-Type": OCI_INDEX_MIME}
            art_filter = qs.get("artifactType", [""])[0]
            if art_filter and not self.server.omit_filters_applied:
                refs = [r for r in refs if r.get("artifactType") == art_filter]
                hdrs["OCI-Filters-Applied"] = "artifactType"
            offset = int(qs.get("offset", ["0"])[0])
            page_size = self.server.referrers_page_size
            if page_size:
                page = refs[offset : offset + page_size]
                if offset + page_size < len(refs):
                    q = f"offset={offset + page_size}"
                    if art_filter:
                        q = f"artifactType={urllib.parse.quote(art_filter)}&{q}"
                    hdrs["Link"] = f'</v2/{repo}/referrers/{tail}?{q}>; rel="next"'
            else:
                page = refs
            body = json.dumps({
                "schemaVersion": 2,
                "mediaType": OCI_INDEX_MIME,
                "manifests": page,
            }).encode()
            return self._reply(200, body, hdrs)
        if not store:
            return self._reply(404, oci_error("NAME_UNKNOWN"))
        if kind == "blobs":
            if tail not in store["blobs"]:
                return self._reply(404, oci_error("BLOB_UNKNOWN"))
            del store["blobs"][tail]
            return self._reply(202)
        if kind == "manifests":
            if tail.startswith(("sha256:", "sha512:")):
                if tail not in store["manifests"]:
                    return self._reply(404, oci_error("MANIFEST_UNKNOWN"))
                del store["manifests"][tail]
                for t in [k for k, v in store["tags"].items() if v == tail]:
                    del store["tags"][t]
                return self._reply(202)
            if tail not in store["tags"]:
                return self._reply(404, oci_error("MANIFEST_UNKNOWN"))
            del store["tags"][tail]
            return self._reply(202)
        self._reply(404)


def make_env(root, host):
    env = os.environ.copy()
    for k, sub in (
        ("CONFIG_HOME", "config"),
        ("RUNTIME_DIR", "run"),
        ("DATA_HOME", "data"),
        ("CACHE_HOME", "cache"),
    ):
        p = root / sub
        p.mkdir(mode=0o700, parents=True, exist_ok=True)
        env["XDG_" + k] = str(p)
    cfg_dir = root / "config/zctr"
    cfg_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    (cfg_dir / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))
    return env


def build_test_image(root, binary, env, tag, size_extra=0):
    fs = root / "fs.tar"
    bb = Path(shutil.which("busybox")).read_bytes()
    with tarfile.open(fs, "w") as tar:
        ti = tarfile.TarInfo("bin/busybox")
        ti.size = len(bb)
        ti.mode = 0o755
        tar.addfile(ti, io.BytesIO(bb))
        if size_extra:
            payload = os.urandom(size_extra)
            pi = tarfile.TarInfo("data.bin")
            pi.size = len(payload)
            pi.mode = 0o644
            tar.addfile(pi, io.BytesIO(payload))
    subprocess.run([binary, "import", str(fs), tag], env=env, check=True, capture_output=True)


def run_cli(binary, env, *args, code=0):
    p = subprocess.run([binary, *args], env=env, capture_output=True, text=True, timeout=30)
    assert p.returncode == code, (args, p.returncode, p.stdout[-400:], p.stderr[-400:])
    return p


def exercise_zctr(binary, root):
    with RegistryServer(("127.0.0.1", 0)) as reg, OffloadServer(("127.0.0.1", 0), reg) as off:
        t1 = threading.Thread(target=reg.serve_forever, daemon=True)
        t2 = threading.Thread(target=off.serve_forever, daemon=True)
        t1.start()
        t2.start()
        try:
            host = reg.addr
            env = make_env(root, host)
            build_test_image(root, binary, env, f"{host}/team-a/app:v1", size_extra=140000)

            # 1. Repository grammar rejection before touching network.
            for bad in (f"{host}/a..b:v1", f"{host}/a___b:v1", f"{host}/a._b:v1", f"{host}/a-.b:v1", f"{host}/Upper:v1"):
                run_cli(binary, env, "pull", bad, code=125)
            assert not reg.repos, reg.repos

            # 2. Quoted-comma Bearer challenge + normal push (no spurious POST Content-Type).
            reg.require_auth = True
            run_cli(binary, env, "push", f"{host}/team-a/app:v1")
            assert any("repository:team-a/app:pull,push" in q for q in reg.token_requests), reg.token_requests
            assert all(ct is None for ct in reg.post_content_types), reg.post_content_types
            reg.require_auth = False

            # 3. Offloaded blob PUT + 307 redirect GET without Authorization leakage.
            reg.offload = off
            reg.require_auth = True
            reg.blob_redirect = True
            build_test_image(root, binary, env, f"{host}/team-a/offload:v1", size_extra=4096)
            run_cli(binary, env, "push", f"{host}/team-a/offload:v1")
            assert off.seen_auth and all(a is None for a in off.seen_auth), off.seen_auth
            run_cli(binary, env, "pull", "--platform", f"linux/{'amd64' if platform.machine() == 'x86_64' else 'arm64'}", f"{host}/team-a/offload:v1")
            assert all(a is None for a in off.seen_auth), off.seen_auth
            reg.offload = None
            reg.blob_redirect = False
            reg.require_auth = False

            # 4. Chunked PATCH upload (OCI-Chunk-Min-Length) + mid-upload cancel DELETE.
            reg.chunk_min = 4096
            build_test_image(root, binary, env, f"{host}/team-a/chunked:v1", size_extra=150000)
            run_cli(binary, env, "push", f"{host}/team-a/chunked:v1")
            reg.fail_patch = True
            build_test_image(root, binary, env, f"{host}/team-a/chunkfail:v1", size_extra=150000)
            run_cli(binary, env, "push", f"{host}/team-a/chunkfail:v1", code=125)
            assert reg.canceled_uploads, "expected DELETE cancel on failed PATCH upload"
            reg.fail_patch = False
            reg.chunk_min = None

            # 5. Cross-repo blob mount (201 zero-PUT) + 202 fallback.
            before_puts = reg.blob_puts
            run_cli(binary, env, "copy", f"docker://{host}/team-a/app:v1", f"docker://{host}/team-b/app:v1")
            assert reg.mount_requests and reg.mount_requests[0][2] == "team-a/app", reg.mount_requests
            assert reg.blob_puts == before_puts, (reg.blob_puts, before_puts)
            reg.mount_reject_fallback = True
            run_cli(binary, env, "copy", f"docker://{host}/team-a/app:v1", f"docker://{host}/team-c/app:v1")
            assert reg.blob_puts > before_puts
            reg.mount_reject_fallback = False

            # 6. Manifest Content-Type parameter stripping & mismatch rejection.
            reg.content_type_suffix = "; charset=utf-8"
            run_cli(binary, env, "image", "inspect", "--remote", f"{host}/team-a/app:v1")
            reg.content_type_suffix = ""
            reg.bad_content_type = True
            bad_ct = run_cli(binary, env, "image", "inspect", "--remote", f"{host}/team-a/app:v1", code=125)
            assert "ManifestMediaTypeMismatch" in bad_ct.stderr, bad_ct.stderr
            reg.bad_content_type = False

            # 7. Warning: 299 deduplication & control-char sanitization on stderr, clean JSON stdout.
            reg.warnings = ['299 - "Deprecation\x07 notice"', '299 - "Deprecation\x07 notice"']
            wp = run_cli(binary, env, "list-tags", f"{host}/team-a/app", "--json")
            assert wp.stderr.count("warning: Deprecation  notice") == 1, repr(wp.stderr)
            assert json.loads(wp.stdout)["Tags"] == ["v1"]
            reg.warnings = []

            # 8. Paginated list-tags with redirect + delete 400/405 mapping.
            run_cli(binary, env, "copy", f"docker://{host}/team-a/app:v1", f"docker://{host}/team-a/app:v2")
            run_cli(binary, env, "copy", f"docker://{host}/team-a/app:v1", f"docker://{host}/team-a/app:v3")
            reg.tags_page_size = 1
            reg.tags_redirect = True
            reg.offload = off
            tp = run_cli(binary, env, "list-tags", f"{host}/team-a/app", "--json")
            assert json.loads(tp.stdout)["Tags"] == ["v1", "v2", "v3"], tp.stdout
            reg.tags_page_size = None
            reg.tags_redirect = False
            reg.offload = None

            reg.delete_mode = "400"
            d400 = run_cli(binary, env, "image", "delete", "--tag-only", f"{host}/team-a/app:v3", code=125)
            assert "RegistryDeleteUnsupported" in d400.stderr, d400.stderr
            reg.delete_mode = "405"
            d405 = run_cli(binary, env, "image", "delete", "--tag-only", f"{host}/team-a/app:v3", code=125)
            assert "RegistryDeleteUnsupported" in d405.stderr, d405.stderr
            reg.delete_mode = None
            run_cli(binary, env, "image", "delete", "--tag-only", f"{host}/team-a/app:v3")

            # 9a. Referrers API (native v1.1 with OCI-Subject, pagination, server & client filter).
            sbom = root / "sbom.json"
            sbom.write_text('{"bomFormat":"CycloneDX"}')
            note = root / "note.txt"
            note.write_text("release note")
            d1 = run_cli(binary, env, "image", "attach", "--artifact-type", "application/vnd.example.sbom+json",
                         "--annotation", "org.example.kind=sbom", f"{host}/team-a/app:v1", f"{sbom}:application/vnd.cyclonedx+json").stdout.strip()
            run_cli(binary, env, "image", "attach", "--artifact-type", "application/vnd.example.note+text",
                    f"{host}/team-a/app:v1", str(note))
            reg.referrers_page_size = 1
            r_all = json.loads(run_cli(binary, env, "image", "referrers", f"{host}/team-a/app:v1").stdout)
            assert len(r_all["manifests"]) == 2, r_all
            r_srv = json.loads(run_cli(binary, env, "image", "referrers", "--artifact-type", "application/vnd.example.sbom+json", f"{host}/team-a/app:v1").stdout)
            assert [m["digest"] for m in r_srv["manifests"]] == [d1], r_srv
            reg.omit_filters_applied = True
            r_cli = json.loads(run_cli(binary, env, "image", "referrers", "--artifact-type", "application/vnd.example.sbom+json", f"{host}/team-a/app:v1").stdout)
            assert [m["digest"] for m in r_cli["manifests"]] == [d1], r_cli
            reg.omit_filters_applied = False
            reg.referrers_page_size = None
            print("PASS [zctr OCI Distribution v1.1 client conformance (9/9 areas)]")
        finally:
            reg.shutdown()
            off.shutdown()

    # 9b. Legacy v1.0 registry (404 /referrers/, no OCI-Subject) -> Referrers Tag Schema fallback.
    with RegistryServer(("127.0.0.1", 0), legacy_no_referrers=True) as legacy:
        lt = threading.Thread(target=legacy.serve_forever, daemon=True)
        lt.start()
        try:
            host = legacy.addr
            env = make_env(root / "legacy", host)
            build_test_image(root, binary, env, f"{host}/legacy/app:v1")
            run_cli(binary, env, "push", f"{host}/legacy/app:v1")
            art = root / "sbom.json"
            att = run_cli(binary, env, "image", "attach", "--artifact-type", "application/vnd.example.sbom+json",
                          f"{host}/legacy/app:v1", f"{art}:application/vnd.cyclonedx+json").stdout.strip()
            # Re-attaching same artifact must not duplicate the entry in the fallback index.
            att2 = run_cli(binary, env, "image", "attach", "--artifact-type", "application/vnd.example.sbom+json",
                           f"{host}/legacy/app:v1", f"{art}:application/vnd.cyclonedx+json").stdout.strip()
            assert att == att2
            refs = json.loads(run_cli(binary, env, "image", "referrers", f"{host}/legacy/app:v1").stdout)
            assert [m["digest"] for m in refs["manifests"]] == [att], refs
            refs_f = json.loads(run_cli(binary, env, "image", "referrers", "--artifact-type", "application/vnd.example.other", f"{host}/legacy/app:v1").stdout)
            assert refs_f["manifests"] == [], refs_f
            # Deleting the referrer removes it from the fallback index.
            run_cli(binary, env, "image", "delete", f"{host}/legacy/app@{att}")
            refs_after = json.loads(run_cli(binary, env, "image", "referrers", f"{host}/legacy/app:v1").stdout)
            assert refs_after["manifests"] == [], refs_after
            print("PASS [zctr Referrers Tag Schema fallback (legacy v1.0 registry)]")
        finally:
            legacy.shutdown()


def run_upstream_conformance(spec_dir, root):
    bin_path = spec_dir / "conformance" / "conformance.test"
    if not bin_path.exists():
        raise SystemExit(f"Missing {bin_path}. Build with `go build -o conformance.test .` inside {spec_dir / 'conformance'}.")
    with RegistryServer(("127.0.0.1", 0)) as reg:
        t = threading.Thread(target=reg.serve_forever, daemon=True)
        t.start()
        try:
            res_dir = root / "conformance-results"
            res_dir.mkdir()
            env = os.environ.copy()
            env.update({
                "OCI_REGISTRY": reg.addr,
                "OCI_TLS": "disabled",
                "OCI_VERSION": "1.1",
                "OCI_REPO1": "conformance/repo1",
                "OCI_REPO2": "conformance/repo2",
                "OCI_RESULTS_DIR": str(res_dir),
                "OCI_API_BLOBS_UPLOAD_CANCEL": "true",
                "OCI_API_MANIFESTS_TAG_PARAM": "true",
                "OCI_LOG": "warn",
            })
            p = subprocess.run([str(bin_path)], cwd=str(spec_dir / "conformance"), env=env, capture_output=True, text=True, timeout=180)
            out = p.stdout + p.stderr
            print(out[-2500:])
            assert p.returncode == 0, f"upstream conformance failed (rc={p.returncode})"
            print("PASS [upstream opencontainers/distribution-spec conformance v1.1]")
        finally:
            reg.shutdown()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", help="Path to zctr executable")
    parser.add_argument("--distribution-spec", default=os.environ.get("OCI_DISTRIBUTION_SPEC", ""))
    args = parser.parse_args()
    binary = str(Path(args.binary).resolve())
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        exercise_zctr(binary, root)
        if args.distribution_spec:
            run_upstream_conformance(Path(args.distribution_spec).resolve(), root)
    print("OCI Distribution v1.1 conformance checks passed")


if __name__ == "__main__":
    main()
