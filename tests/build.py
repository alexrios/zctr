"""Build and serve a multi-stage image without a registry or build daemon."""
import concurrent.futures
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())


def call(*args, status=0):
    p = subprocess.run([binary, *args], timeout=35, text=True, capture_output=True)
    assert p.returncode == status, (args, p.returncode, p.stderr[-800:])
    return p.stdout.strip(), p.stderr


def z(*args, **kwargs):
    return call(*args, **kwargs)[0]


def build(context, *args, tag="demo:latest", **kwargs):
    return call("build", "--network=none", "--pull=never", "-t", tag, *args, context, **kwargs)


def verify_web(tag, body):
    cid = z("run", "-d", "--pull=never", "-p", "127.0.0.1::8888", tag)
    try:
        host, port = z("port", cid, "8888").rsplit(":", 1)
        assert host == "127.0.0.1"
        deadline = time.monotonic() + 8
        while True:
            try:
                conn = http.client.HTTPConnection(host, int(port), timeout=1)
                conn.request("GET", "/")
                r = conn.getresponse()
                assert r.status == 200 and r.read() == body
                conn.close()
                break
            except (OSError, http.client.HTTPException):
                assert time.monotonic() < deadline, z("logs", cid)
                time.sleep(.03)
        while json.loads(z("inspect", cid))["health"]["status"] != "healthy":
            assert time.monotonic() < deadline, z("inspect", cid)
            time.sleep(.04)
    finally:
        z("rm", "-f", cid)


recipe = """ARG BASE=scratch
FROM $BASE AS tools
COPY --chmod=755 busybox /bin/busybox
SHELL ["/bin/busybox","sh","-ec"]
USER 0
ARG GREETING=hello
WORKDIR /source
ENV FORMAT="a quoted value"
ADD assets/ ./
COPY ["input file", "message"]
RUN test ! -e ignored && test ! -e sub/discard.secret && test -e sub/keep.secret && \\
    echo "$GREETING $(/bin/busybox cat message)" >/tmp/index.html

FROM scratch AS app
COPY --from=0 /bin/busybox /bin/busybox
COPY --from=tools /tmp/index.html /www/
WORKDIR /www
LABEL org.example.kind=demo
EXPOSE 8888/tcp 8889/udp
VOLUME ["/data"]
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=200ms --retries=2 CMD ["/bin/busybox","test","-f","/www/index.html"]
ENTRYPOINT ["/bin/busybox"]
CMD ["httpd","-f","-p","8888","-h","/www"]
"""


def exercise(root):
    ctx = root / "app"
    (ctx / "assets/sub").mkdir(parents=True)
    (ctx / "Containerfile").write_text(recipe)
    (ctx / ".dockerignore").write_text("assets/ignored\n**/*.secret\n!assets/sub/keep.secret\n")
    (ctx / "assets/sub/keep.secret").write_text("included")
    (ctx / "assets/sub/discard.secret").write_text("excluded")
    (ctx / "assets/ignored").write_text("excluded")
    (ctx / "input file").write_text("world")
    shutil.copyfile(shutil.which("busybox"), ctx / "busybox")
    first, cold = build(ctx)
    assert first.startswith("sha256:") and "CACHED" not in cold
    verify_web("demo:latest", b"hello world\n")
    meta = json.loads(z("image", "inspect", "demo"))
    cfg = meta["config"]
    assert cfg["Labels"]["org.example.kind"] == "demo"
    assert set(cfg["ExposedPorts"]) == {"8888/tcp", "8889/udp"}
    assert cfg["Volumes"] == {"/data": {}} and cfg["StopSignal"] == "SIGTERM"
    assert cfg["WorkingDir"] == "/www" and len(meta["layers"]) == 3
    z("gc")
    second, warm = build(ctx)
    assert first == second and warm.count("CACHED") == 18, warm
    # Reuse never exempts a new build from verifying the underlying bytes.
    blob = root / "cache/zctr/blobs/sha256" / meta["layers"][0]["digest"][7:]
    original = blob.read_bytes()
    blob.write_bytes(bytes([original[0] ^ 1]) + original[1:])
    try:
        assert "DigestMismatch" in build(ctx, status=125)[1]
    finally:
        blob.write_bytes(original)
    (ctx / "assets/ignored").write_text("different, still excluded")
    assert build(ctx) == (second, warm)
    original_inode = blob.stat().st_ino
    assert build(ctx, "--no-cache") == (first, cold)
    assert blob.stat().st_ino == original_inode
    target, log = build(ctx, "--target=tools", tag="tools:only")
    assert target != first and "Stage 1" not in log
    # The normal runtime mounts tmpfs on /tmp. View the image before start.
    stage = z("create", "--network=none", "tools:only", "/bin/busybox", "true")
    z("cp", stage + ":/tmp/index.html", root / "intermediate")
    assert (root / "intermediate").read_bytes() == b"hello world\n"
    z("rm", stage)
    changed, log = build(ctx, "--build-arg", "GREETING=bye")
    assert changed != first and "RUN CACHED" not in log
    verify_web("demo:latest", b"bye world\n")
    (ctx / "input file").write_text("zctr")
    edited, log = build(ctx)
    assert edited not in (first, changed) and "RUN CACHED" not in log
    assert "ADD CACHED" in log
    verify_web("demo:latest", b"hello zctr\n")
    assert "GREETING" not in z("history", "--json", "demo")

    file = ctx / "Dockerfile"
    (ctx / "Containerfile").unlink()
    (ctx / "link").symlink_to(root)
    for bad in ("COPY ../outside /bad", "COPY link/file /bad", "COPY assets/ignored /bad",
                "ADD https://example.invalid/archive /bad", "RUN [\"/not-here\"]", "UNKNOWN xyz"):
        file.write_text("FROM scratch\n" + bad + "\n")
        build(ctx, status=125)
        assert json.loads(z("image", "inspect", "demo"))["digest"] == edited
    file.write_text("""FROM scratch AS seed
COPY --chmod=755 busybox /usr/bin/busybox
RUN ["/usr/bin/busybox","ln","-s","usr/bin","/bin"]
RUN ["/usr/bin/busybox","ln","-s","/usr/bin","/absolute"]
FROM seed
COPY assets/message /bin/data
COPY --from=seed /usr/bin/busybox /absolute/sh
COPY assets/message /absolute
RUN ["/bin/sh","-ec","test -L /bin && test -L /absolute && test -s /usr/bin/data && test -s /usr/bin/message"]
CMD ["/bin/busybox","cat","/absolute/data"]
""")
    (ctx / "assets/message").write_text("inside image")
    build(ctx, tag="paths")
    assert z("run", "--rm", "--network=none", "paths") == "inside image"
    file.write_text("""FROM paths
RUN ["/bin/busybox","ln","-s","/missing","/dangling"]
COPY assets/message /dangling/file
""")
    assert "InvalidCopyDestination" in build(ctx, tag="invalid", status=125)[1]
    file.write_text(recipe)
    build(ctx, "--target=missing", status=125)
    file.write_text("FROM scratch\nCOPY busybox /bin/busybox\nCMD [\"/bin/busybox\",\"true\"]\n")
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        ids = list(pool.map(lambda i: build(ctx, tag=f"parallel:{i}")[0], range(3)))
    assert len(set(ids)) == 1
    assert json.loads(z("builder", "du", "--json"))
    z("builder", "prune")
    assert json.loads(z("builder", "ls", "--json")) == []

    # Exercise -f, COPY globs, --chown, external --from, predefined ARGs,
    # continuation comments, HEALTHCHECK NONE and --platform builds.
    (ctx / "assets/one.txt").write_text("one")
    (ctx / "assets/two.txt").write_text("two")
    alt = root / "custom.Containerfile"
    alt.write_text("""FROM demo:latest
ARG TARGETOS
ARG TARGETARCH
COPY --from=tools:only /bin/busybox /opt/busybox
SHELL ["/opt/busybox", "sh", "-ec"]
COPY --chown=42:43 --chmod=640 assets/*.txt /notes/
RUN test "$TARGETOS" = linux && \\
    # inline comment inside continuation
    test -n "$TARGETARCH" && test -f /notes/one.txt && test -f /notes/two.txt
HEALTHCHECK NONE
CMD ["/opt/busybox", "stat", "-c", "%u:%g:%a", "/notes/one.txt"]
""")
    build(ctx, "-f", alt, tag="extended:v1")
    ext_meta = json.loads(z("image", "inspect", "extended:v1"))
    assert ext_meta["config"]["Healthcheck"]["Test"] == ["NONE"]
    cid = z("create", "--network=none", "--userns=single", "extended:v1")
    z("cp", cid + ":/notes/one.txt", root / "copied-note")
    assert (root / "copied-note").read_text() == "one"
    z("rm", cid)

    foreign_recipe = root / "foreign.Containerfile"
    foreign_recipe.write_text("""FROM --platform=$TARGETPLATFORM scratch
ARG TARGETARCH
ENV BUILT_FOR=$TARGETARCH
COPY assets/one.txt /arch.txt
""")
    build(ctx, "-f", foreign_recipe, "--platform=linux/arm64", tag="foreign:arm64")
    arm_meta = json.loads(z("image", "inspect", "--platform=linux/arm64", "foreign:arm64"))
    assert arm_meta["platform"]["architecture"] == "arm64"
    assert "BUILT_FOR" in arm_meta["environment_keys"]
    foreign_recipe.write_text("FROM --platform=linux/riscv64 scratch\nRUN [\"/bin/true\"]\n")
    assert "ForeignBuildRunUnsupported" in build(ctx, "-f", foreign_recipe, status=125)[1]

    assert not z("ps", "-a").splitlines()[1:]
    assert not list((root / "run/zctr/containers").iterdir())
    assert not list((root / "data/zctr/containers").iterdir())
    verify_web("demo:latest", b"hello zctr\n")


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        os.environ["XDG_" + key] = str(root / sub)
    exercise(root)
print("Multi-stage HTTP, cache reuse and invalidation, metadata, target, isolation and cleanup passed")
