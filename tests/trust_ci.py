"""Acceptance tests for Case 5: keyless OIDC/Fulcio X.509 signing & verification,
GPG OpenPGP signing & isolated-keyring verification, and docker CLI shim."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import urllib.parse

binary = str(Path(sys.argv[1]).resolve())
OIDC_ISSUER = "https://token.actions.githubusercontent.com"
CERT_ID = "https://github.com/alexrios/zctr/.github/workflows/ci.yml@refs/heads/main"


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
        self.reply(202, b"", {"Location": f"http://{self.server.addr}/v2/{repo}/blobs/uploads/{uid}", "Range": f"0-{end}"})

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


def make_ca(root, name="ca"):
    key = root / f"{name}.key"
    crt = root / f"{name}.crt"
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
        "-nodes", "-days", "2", "-subj", f"/CN=zctr-test-{name}",
        "-keyout", str(key), "-out", str(crt),
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return key, crt


def make_fulcio(root, ca_key, ca_crt):
    class FulcioHandler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            if self.path != "/api/v2/signingCert":
                self.send_response(404)
                self.end_headers()
                return
            auth = self.headers.get("Authorization", "")
            if not auth.startswith("Bearer "):
                self.send_response(401)
                self.end_headers()
                return
            n = int(self.headers.get("Content-Length", "0"))
            req = json.loads(self.rfile.read(n))
            pub_pem = req["publicKeyRequest"]["publicKey"]["content"]
            with tempfile.TemporaryDirectory(dir=root) as td:
                td = Path(td)
                # Build X.509 leaf cert carrying the caller's ephemeral P-256 SPKI via openssl -force_pubkey
                dummy_key = td / "dummy.key"
                csr = td / "leaf.csr"
                pub_file = td / "leaf.pub"
                ext_file = td / "ext.cnf"
                leaf_crt = td / "leaf.crt"
                pub_file.write_text(pub_pem)
                subprocess.run([
                    "openssl", "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                    "-nodes", "-subj", "/CN=keyless-leaf", "-keyout", str(dummy_key), "-out", str(csr),
                ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                ext_file.write_text(
                    "basicConstraints=critical,CA:FALSE\n"
                    "keyUsage=critical,digitalSignature\n"
                    f"subjectAltName=URI:{CERT_ID}\n"
                    f"1.3.6.1.4.1.57264.1.8=ASN1:UTF8String:{OIDC_ISSUER}\n"
                )
                subprocess.run([
                    "openssl", "x509", "-req", "-in", str(csr), "-force_pubkey", str(pub_file),
                    "-CA", str(ca_crt), "-CAkey", str(ca_key), "-CAcreateserial",
                    "-days", "1", "-extfile", str(ext_file), "-out", str(leaf_crt),
                ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                body = json.dumps({
                    "signedCertificateEmbeddedSct": {
                        "chain": {"certificates": [leaf_crt.read_text(), ca_crt.read_text()]},
                    }
                }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    srv = ThreadingHTTPServer(("127.0.0.1", 0), FulcioHandler)
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    return srv, th


def make_env(root, sub="main"):
    env = os.environ.copy()
    for k, part in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        p = root / sub / part
        p.mkdir(mode=0o700, parents=True, exist_ok=True)
        env["XDG_" + k] = str(p)
    env.pop("ZCTR_CONFIG", None)
    return env


def z(env, *args, status=0, exe=None, cwd=None):
    p = subprocess.run([exe or binary, *args], env=env, cwd=cwd, capture_output=True, text=True, timeout=60)
    assert p.returncode == status, (args, p.returncode, p.stdout[-400:], p.stderr[-800:])
    return p.stdout.strip(), p.stderr


def make_base(root, env, tag="local/tci-base:v1"):
    bb = Path(shutil.which("busybox")).read_bytes()
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        ti = tarfile.TarInfo("bin/busybox")
        ti.size = len(bb)
        ti.mode = 0o755
        tf.addfile(ti, io.BytesIO(bb))
        for link in ("sh", "echo"):
            sl = tarfile.TarInfo(f"bin/{link}")
            sl.type = tarfile.SYMTYPE
            sl.linkname = "busybox"
            tf.addfile(sl)
    tar_path = root / "base.tar"
    tar_path.write_bytes(buf.getvalue())
    z(env, "import", str(tar_path), tag)
    return tag


def make_fake_jwt():
    hdr = base64.urlsafe_b64encode(b'{"alg":"RS256"}').rstrip(b"=").decode()
    pld = base64.urlsafe_b64encode(json.dumps({"iss": OIDC_ISSUER, "sub": CERT_ID}).encode()).rstrip(b"=").decode()
    return f"{hdr}.{pld}.sig"


def exercise(root):
    env = make_env(root, "primary")
    base_tag = make_base(root, env)
    ca_key, ca_crt = make_ca(root, "ca")
    _, bad_ca_crt = make_ca(root, "badca")

    reg, reg_th = ThreadingHTTPServer(("127.0.0.1", 0), _RegistryHandler), None
    reg.addr = f"127.0.0.1:{reg.server_port}"
    reg.repos, reg.uploads, reg.seq = {}, {}, 0
    reg_th = threading.Thread(target=reg.serve_forever, daemon=True)
    reg_th.start()

    fulcio, f_th = make_fulcio(root, ca_key, ca_crt)
    try:
        host = reg.addr
        furl = f"http://127.0.0.1:{fulcio.server_port}"
        cdir = Path(env["XDG_CONFIG_HOME"]) / "zctr"
        cdir.mkdir(mode=0o700, parents=True, exist_ok=True)
        (cdir / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))

        # 1. Keyless OIDC / Fulcio sign + verify + negative checks + policy.json
        keyless_ref = f"{host}/ci/keyless:v1"
        z(env, "tag", base_tag, keyless_ref)
        z(env, "push", keyless_ref)
        jwt = make_fake_jwt()
        z(env, "image", "sign", "--fulcio-url", furl, "--oidc-token", jwt, f"docker://{keyless_ref}")
        z(env, "image", "verify", "--ca-roots", str(ca_crt), "--cert-identity", CERT_ID, "--cert-oidc-issuer", OIDC_ISSUER, f"docker://{keyless_ref}")
        z(env, "image", "verify", "--ca-roots", str(ca_crt), "--cert-identity-prefix", "https://github.com/alexrios/zctr/", "--cert-oidc-issuer", OIDC_ISSUER, f"docker://{keyless_ref}")
        z(env, "image", "verify", "--ca-roots", str(ca_crt), "--cert-identity-prefix", "https://github.com/other/", "--cert-oidc-issuer", OIDC_ISSUER, f"docker://{keyless_ref}", status=125)
        # SIGSTORE_ID_TOKEN env fallback
        env_tok = dict(env, SIGSTORE_ID_TOKEN=jwt)
        env_tok_ref = f"{host}/ci/keyless-env:v1"
        z(env, "tag", base_tag, env_tok_ref)
        z(env, "push", env_tok_ref)
        z(env_tok, "image", "sign", "--fulcio-url", furl, f"docker://{env_tok_ref}")
        z(env, "image", "verify", "--ca-roots", str(ca_crt), "--cert-identity", CERT_ID, "--cert-oidc-issuer", OIDC_ISSUER, f"docker://{env_tok_ref}")
        # Negative: wrong identity, wrong issuer, wrong CA
        z(env, "image", "verify", "--ca-roots", str(ca_crt), "--cert-identity", "https://evil.example/id", "--cert-oidc-issuer", OIDC_ISSUER, f"docker://{keyless_ref}", status=125)
        z(env, "image", "verify", "--ca-roots", str(ca_crt), "--cert-identity", CERT_ID, "--cert-oidc-issuer", "https://evil.example", f"docker://{keyless_ref}", status=125)
        z(env, "image", "verify", "--ca-roots", str(bad_ca_crt), "--cert-identity", CERT_ID, "--cert-oidc-issuer", OIDC_ISSUER, f"docker://{keyless_ref}", status=125)

        pol_fulcio = root / "pol-fulcio.json"
        pol_fulcio.write_text(json.dumps({
            "default": [{"type": "reject"}],
            "transports": {"docker": {host: [{"type": "sigstoreSigned", "fulcio": {"caPath": str(ca_crt), "oidcIssuer": OIDC_ISSUER, "subjectURI": CERT_ID}}]}},
        }))
        cold1 = make_env(root, "cold-fulcio")
        cd1 = Path(cold1["XDG_CONFIG_HOME"]) / "zctr"
        cd1.mkdir(mode=0o700, parents=True, exist_ok=True)
        (cd1 / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))
        z(cold1, "pull", "--policy", str(pol_fulcio), keyless_ref)

        # Inline base64 caData + subjectURIPrefix in policy.json
        ca_b64 = base64.b64encode(ca_crt.read_bytes()).decode()
        pol_prefix = root / "pol-fulcio-prefix.json"
        pol_prefix.write_text(json.dumps({
            "default": [{"type": "reject"}],
            "transports": {"docker": {host: [{"type": "sigstoreSigned", "fulcio": {"caData": ca_b64, "oidcIssuer": OIDC_ISSUER, "subjectURIPrefix": "https://github.com/alexrios/"}}]}},
        }))
        cold1b = make_env(root, "cold-fulcio-prefix")
        cd1b = Path(cold1b["XDG_CONFIG_HOME"]) / "zctr"
        cd1b.mkdir(mode=0o700, parents=True, exist_ok=True)
        (cd1b / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))
        z(cold1b, "pull", "--policy", str(pol_prefix), keyless_ref)

        # Static X.509 certificate signing (--key KEY --cert CERT)
        key_prefix = root / "static-sig"
        z(env, "image", "keygen", "-o", str(key_prefix))
        static_ref = f"{host}/ci/static-x509:v1"
        z(env, "tag", base_tag, static_ref)
        z(env, "push", static_ref)
        static_csr = root / "static.csr"
        static_ext = root / "static.ext"
        static_crt = root / "static.crt"
        dummy_k = root / "dummy.key"
        subprocess.run([
            "openssl", "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-nodes", "-subj", "/CN=static-leaf", "-keyout", str(dummy_k), "-out", str(static_csr),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        static_ext.write_text(
            "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n"
            f"subjectAltName=URI:{CERT_ID}\n1.3.6.1.4.1.57264.1.8=ASN1:UTF8String:{OIDC_ISSUER}\n"
        )
        subprocess.run([
            "openssl", "x509", "-req", "-in", str(static_csr), "-force_pubkey", f"{key_prefix}.pub",
            "-CA", str(ca_crt), "-CAkey", str(ca_key), "-CAcreateserial",
            "-days", "1", "-extfile", str(static_ext), "-out", str(static_crt),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        z(env, "image", "sign", "--key", f"{key_prefix}.key", "--cert", str(static_crt), "--cert-chain", str(ca_crt), f"docker://{static_ref}")
        z(env, "image", "verify", "--ca-roots", str(ca_crt), "--cert-identity", CERT_ID, "--cert-oidc-issuer", OIDC_ISSUER, f"docker://{static_ref}")

        # 2. GPG signing & isolated-keyring verification
        if shutil.which("gpg"):
            gnupg = root / "gnupg-signer"
            gnupg.mkdir(mode=0o700)
            gpg_env = dict(env)
            gpg_env["GNUPGHOME"] = str(gnupg)
            batch = root / "gpg-batch"
            batch.write_text(
                "%no-protection\nKey-Type: EDDSA\nKey-Curve: ed25519\n"
                "Name-Real: zctr-test\nName-Email: test@example.invalid\nExpire-Date: 0\n%commit\n"
            )
            subprocess.run(["gpg", "--batch", "--generate-key", str(batch)], env=gpg_env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            pub_asc = root / "signer.pub.asc"
            subprocess.run(["gpg", "--armor", "--export", "test@example.invalid"], env=gpg_env, check=True, stdout=pub_asc.open("wb"))
            fpr_out = subprocess.check_output(["gpg", "--with-colons", "--fingerprint", "test@example.invalid"], env=gpg_env, text=True)
            fpr = [l.split(":")[9] for l in fpr_out.splitlines() if l.startswith("fpr:")][0]

            # Generate a second untrusted key to test rejection
            gnupg2 = root / "gnupg-other"
            gnupg2.mkdir(mode=0o700)
            gpg_env2 = dict(env)
            gpg_env2["GNUPGHOME"] = str(gnupg2)
            batch2 = root / "gpg-batch2"
            batch2.write_text(
                "%no-protection\nKey-Type: EDDSA\nKey-Curve: ed25519\n"
                "Name-Real: other\nName-Email: other@example.invalid\nExpire-Date: 0\n%commit\n"
            )
            subprocess.run(["gpg", "--batch", "--generate-key", str(batch2)], env=gpg_env2, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            other_asc = root / "other.pub.asc"
            subprocess.run(["gpg", "--armor", "--export", "other@example.invalid"], env=gpg_env2, check=True, stdout=other_asc.open("wb"))

            gpg_ref = f"{host}/ci/gpg:v1"
            z(gpg_env, "copy", "--sign-by", fpr, base_tag, f"docker://{gpg_ref}")
            z(env, "image", "verify", "--gpg-keyring", str(pub_asc), "--gpg-id", fpr, f"docker://{gpg_ref}")
            z(env, "image", "verify", "--gpg-keyring", str(other_asc), f"docker://{gpg_ref}", status=125)
            gpg_hd_ref = f"{host}/ci/gpg-hd:v1"
            z(env, "tag", base_tag, gpg_hd_ref)
            z(env, "push", gpg_hd_ref)
            z(env, "image", "sign", "--gpg-key", fpr, "--gpg-homedir", str(gnupg), f"docker://{gpg_hd_ref}")
            z(env, "image", "verify", "--gpg-keyring", str(pub_asc), "--gpg-id", fpr[-16:].lower(), f"docker://{gpg_hd_ref}")

            pol_gpg = root / "pol-gpg.json"
            pol_gpg.write_text(json.dumps({
                "default": [{"type": "reject"}],
                "transports": {"docker": {host: [{"type": "signedBy", "keyType": "GPGKeys", "keyPath": str(pub_asc), "gpgIdentity": fpr}]}},
            }))
            cold2 = make_env(root, "cold-gpg")
            cd2 = Path(cold2["XDG_CONFIG_HOME"]) / "zctr"
            cd2.mkdir(mode=0o700, parents=True, exist_ok=True)
            (cd2 / "registries.json").write_text(json.dumps([{"host": host, "http": True}]))
            z(cold2, "pull", "--policy", str(pol_gpg), gpg_ref)

        # 3. docker CLI compatibility shim via argv[0] symlink & generate docker-shim
        shim_path = root / "docker"
        shim_path.symlink_to(binary)
        short_v, _ = z(env, "-v", exe=str(shim_path))
        assert short_v.startswith("zctr "), short_v
        ver_json, _ = z(env, "version", "--format", "{{json .}}", exe=str(shim_path))
        assert json.loads(ver_json)["os"] == "linux", ver_json
        info_json, _ = z(env, "info", "--format", "{{json .}}", exe=str(shim_path))
        assert json.loads(info_json)["rootless"] is True, info_json
        run_out, _ = z(env, "run", "--rm", "--network=none", "--pull=never", base_tag, "echo", "shim-ok", exe=str(shim_path))
        assert run_out == "shim-ok", run_out

        ctx = root / "ctx"
        ctx.mkdir()
        (ctx / "Dockerfile").write_text(f"FROM {base_tag}\nLABEL via=shim\n")
        z(env, "build", "--load", "--progress=plain", "--pull=false", "--network=none", "-t", "local/shim-plain:v1", str(ctx), exe=str(shim_path))
        z(env, "buildx", "build", "--load", "--progress=plain", "--network=none", "-t", "local/shim-built:v1", str(ctx), exe=str(shim_path))
        z(env, "rmi", "-f", "local/shim-plain:v1", "local/shim-built:v1", exe=str(shim_path))
        # rmi -f with digest removes multiple tags pointing to the same digest
        z(env, "tag", base_tag, "local/dup-a:v1")
        z(env, "tag", base_tag, "local/dup-b:v1")
        dup_dig = json.loads(z(env, "image", "inspect", base_tag)[0])["digest"]
        z(env, "rmi", "-f", dup_dig, exe=str(shim_path))
        gen_shim, _ = z(env, "generate", "docker-shim")
        assert gen_shim.startswith("#!/bin/sh") and "docker" in gen_shim, gen_shim
    finally:
        fulcio.shutdown()
        fulcio.server_close()
        f_th.join(timeout=5)
        reg.shutdown()
        reg.server_close()
        reg_th.join(timeout=5)
    print("Keyless OIDC/Fulcio X.509, GPG signing/isolated verification and docker CLI shim passed")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
