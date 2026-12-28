"""Local distribution v2 acceptance via a disposable registry and synthetic credentials."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

password = "zctr-disposable-registry-only"
user = "fixture"
registry = shutil.which("docker-registry") or shutil.which("registry")
passwd = shutil.which("htpasswd")
if not registry or not passwd:
    raise SystemExit("The registry suite requires docker-registry and htpasswd on PATH.")


def cli(*args, code=0, stdin=None):
    p = subprocess.run([binary, *args], text=True, capture_output=True, timeout=120, input=stdin)
    assert password not in p.stdout + p.stderr
    assert p.returncode == code, (args[0], p.returncode, p.stderr[-500:])
    return p.stdout.strip()


def xdg(root):
    for k, part in (("CONFIG_HOME", "config"), ("RUNTIME_DIR", "runtime"),
                    ("CACHE_HOME", "cache"), ("DATA_HOME", "data")):
        os.environ["XDG_" + k] = str(root / part)


def verify(root, host):
    xdg(root)
    config = root / "config/zctr"
    config.mkdir(mode=0o700, parents=True)
    settings = config / "registries.json"
    settings.write_text(json.dumps([dict(host=host, http=True)]))
    login = ["login", host, "-u", user, "--password-stdin"]
    cli(*login, code=125, stdin="incorrect-test-value\n")
    assert not list(config.glob("auth-*"))
    assert host in cli(*login, stdin=password + "\n")
    record, = config.glob("auth-*.json")
    assert record.stat().st_mode & 0o777 == 0o600
    print("Authenticated local registry using a private synthetic credential", flush=True)
    cli("pull", "alpine")
    src = json.loads(cli("image", "inspect", "alpine"))
    assert src["platform"]["os"] == "linux"
    assert json.loads(cli("history", "--json", "alpine"))
    name = host + "/zctr/probe:test"
    assert cli("tag", "alpine", name) == name
    first = json.loads(cli("push", "--json", name))
    assert first["uploaded"] == len(src["layers"]) + 1 and first["reused"] == 0, first
    second = json.loads(cli("push", "--json", name))
    assert second["uploaded"] == 0 and second["reused"] == first["uploaded"]
    assert first["digest"] == src["manifest_digest"]
    os.environ["XDG_CACHE_HOME"] = str(root / "fresh")
    cli("pull", name)
    assert cli("run", "--network=none", "--pull=never", "--rm", name, "echo", "roundtrip") == "roundtrip"
    cli("logout", host)
    assert not record.exists()
    cli("pull", name, code=125)
    print("Private push, repeat blob reuse, cold pull, rootless execution and logout passed", flush=True)


@contextmanager
def local_registry(base):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    host = f"127.0.0.1:{port}"
    htpasswd = base / "htpasswd"
    subprocess.run([passwd, "-icB", str(htpasswd), user], input=password + "\n",
                   text=True, capture_output=True, check=True)
    config = base / "registry.yaml"
    config.write_text(f"""version: 0.1
log:
  level: error
storage:
  filesystem:
    rootdirectory: {base / "objects"}
http:
  addr: {host}
auth:
  htpasswd:
    realm: zctr-test
    path: {htpasswd}
""")
    with (base / "registry.log").open("wb") as log:
        server = subprocess.Popen([registry, "serve", str(config)], stdout=log, stderr=log,
                                  env={k: v for k, v in os.environ.items() if not k.startswith("REGISTRY_")})
        try:
            deadline = time.monotonic() + 10
            while True:
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=1):
                        break
                except OSError:
                    assert server.poll() is None and time.monotonic() < deadline, "Registry did not start"
                    time.sleep(.05)
            yield host
        finally:
            server.terminate()
            try:
                server.wait(5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()

if __name__ == "__main__":
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        with local_registry(base) as host:
            verify(base, host)
