"""Offline lifecycle, ownership and failure cases for the Compose subset."""
import concurrent.futures
import http.client
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())


def run(*args, status=0):
    result = subprocess.run([binary, *args], capture_output=True, text=True, timeout=35)
    assert result.returncode == status, (args, result.returncode, result.stderr[-1000:])
    return result.stdout.strip(), result.stderr


def z(*args):
    return run(*args)[0]


def compose(*args, name="demo"):
    return z("compose", "-p", name, *args)


def status():
    rows = json.loads(compose("ps", "--json"))
    return {row["service"]: row for row in rows}


def web(row):
    port = row["ports"][0]
    assert port["host_ip"] == "127.0.0.1" and port["container_port"] == 8080
    connection = http.client.HTTPConnection(port["host_ip"], port["host_port"], timeout=3)
    connection.request("GET", "/")
    response = connection.getresponse()
    assert response.status == 200 and response.read() == b"hello world\n"
    connection.close()


file = Path("compose.yaml")
document = r"""
name: demo
services:
  app:
    image: local/tools
    stop_grace_period: 0s
    command:
      - /bin/busybox
      - sh
      - -ec
      - |
        test "$$FROM_FILE" = inherited
        test "$$MESSAGE" = "hello world"
        test -f /data/ready
        /bin/busybox cat /input > /www/index.html
        echo "$$MESSAGE"
        exec /bin/busybox httpd -f -p 8080 -h /www
    ports: ["127.0.0.1::8080"]
    volumes:
      - data:/data:ro
      - type: bind
        source: ./input
        target: /input
        read_only: true
    networks: [default, backend]
    depends_on:
      db: {condition: service_healthy}
      migrate: {condition: service_completed_successfully}
    env_file: app.env
    environment:
      MESSAGE: "$ZCTR_TEST_MESSAGE ${ZCTR_TEST_NEXT:-world}"
      PASSWORD: "$ZCTR_TEST_PASS"
    healthcheck:
      test: ["CMD", "/bin/busybox", "wget", "-qO-", "http://127.0.0.1:8080/"]
      interval: 100ms
      retries: 10
  db:
    image: local/tools
    stop_grace_period: 0s
    build:
      context: ./tools
      dockerfile: Containerfile
      args: {VERSION: "$ZCTR_TEST_PASS"}
      target: test
    networks:
      backend:
        aliases: [database]
    command: ["/bin/busybox", "sh", "-ec", "/bin/busybox sleep 0.4 && echo up >> /data/ready && exec /bin/busybox sleep 120"]
    volumes: [data:/data]
    healthcheck:
      test: ["CMD", "/bin/busybox", "test", "-f", "/data/ready"]
      interval: 100ms
      retries: 20
  migrate:
    image: local/tools
    stop_grace_period: 0s
    network_mode: none
    command: ["/bin/busybox", "true"]
volumes:
  data:
networks:
  backend:
    internal: true
"""


def exercise():
    ctx = Path("tools")
    ctx.mkdir()
    (ctx / "Containerfile").write_text("""FROM scratch AS test
ARG VERSION
COPY --chmod=755 busybox /bin/busybox
WORKDIR /www
CMD ["/bin/busybox", "sleep", "120"]
""")
    shutil.copyfile(shutil.which("busybox"), ctx / "busybox")
    Path(".env").write_text("ZCTR_TEST_MESSAGE=ignored\nZCTR_TEST_PASS='test-only-123'\n")
    Path("app.env").write_text("FROM_FILE=inherited\nMESSAGE=low\n")
    Path("input").write_text("hello world\n")
    os.environ["ZCTR_TEST_MESSAGE"] = "hello"
    for contents, message in (
        ("services: {one: {image: scratch, privileged: true}}", "privileged"),
        ("services: {one: {image: scratch, depends_on: [one]}}", "Circular"),
        ("services: {one: {image: scratch, volumes: [unknown:/data]}}", "Undeclared"),
        ("services: {one: {image: scratch, image: other}}", "Duplicate"),
        ("services: {one: {image: '${ZCTR_UNSET:?required}'}}", "MissingComposeVariable"),
    ):
        file.write_text(contents)
        assert message in run("compose", "up", "-d", status=125)[1]
    file.write_text(document)
    config = z("compose", "-f", file, "config", "--json")
    assert json.loads(config)["name"] == "demo"
    assert "test-only-123" not in config and "<redacted>" in config
    assert compose("config", "--services").splitlines() == ["db", "migrate", "app"]
    assert not compose("config", "-q")
    compose("build", "--no-cache")
    z("volume", "create", "demo_data")
    assert "OwnedOutsideProject" in run("compose", "up", "-d", status=125)[1]
    compose("down", "-v")
    assert "demo_data" in z("volume", "ls", "-q")
    z("volume", "rm", "demo_data")
    z("network", "create", "demo_backend")
    assert "OwnedOutsideProject" in run("compose", "up", "-d", status=125)[1]
    compose("down", "-v")
    assert "demo_backend" in z("network", "ls", "-q")
    z("network", "rm", "demo_backend")

    compose("up", "--no-build", "--wait", "--wait-timeout", "10", "app")
    before = status()
    assert before["app"]["health"] == before["db"]["health"] == "healthy"
    assert before["migrate"]["exit_code"] == 0
    web(before["app"])
    assert compose("exec", "-T", "app", "/bin/busybox", "cat", "/data/ready") == "up"
    assert compose("logs", "--tail", "1", "app") == "hello world"
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(lambda _: compose("up", "-d"), range(2)))
    assert status()["app"]["id"] == before["app"]["id"]
    compose("up", "-d", "db", name="other")
    assert len(compose("ps", "-q", name="other").splitlines()) == 1
    compose("down", "-v", name="other")
    web(status()["app"])
    compose("restart")
    compose("up", "--wait")
    web(status()["app"])
    compose("stop")
    assert status()["app"]["state"] == "stopped"
    compose("start")
    compose("up", "--wait")
    web(status()["app"])
    compose("down")
    assert not status() and "demo_data" in z("volume", "ls", "-q")
    assert not z("network", "ls", "-q")
    compose("up", "--wait")
    assert compose("exec", "-T", "db", "/bin/busybox", "cat", "/data/ready").count("up") >= 2

    file.write_text("name: demo\nservices: {db: {image: local/tools, network_mode: none}}\n")
    assert "orphan service app retained" in run("compose", "down")[1]
    assert "demo-app-1" in z("ps")
    compose("down", "-v", "--remove-orphans")
    assert not z("volume", "ls", "-q") and not z("network", "ls", "-q")
    file.write_text("""name: demo
services:
  bad:
    image: local/tools
    stop_grace_period: 0s
    healthcheck: {test: [CMD, /bin/busybox, "false"], interval: 100ms, retries: 1}
""")
    assert "ServiceUnhealthy" in run("compose", "up", "--wait", status=125)[1]
    assert not status() and not z("network", "ls", "-q")
    file.write_text("name: demo\nservices: {app: {image: local/tools, network_mode: none, stop_grace_period: 0s}}\n")
    client = subprocess.Popen([binary, "compose", "up"], stdout=subprocess.PIPE, text=True)
    try:
        assert len(client.stdout.readline().strip()) == 32
        time.sleep(.15)
        client.send_signal(signal.SIGINT)
        assert client.wait(10) == 130
        assert status()["app"]["state"] == "stopped"
    finally:
        if client.poll() is None:
            client.kill()
            client.wait()
    compose("down", "-v")
    assert Path("input").read_text() == "hello world\n"

    # Exercise security/runtime options, pull_policy, ulimits, healthcheck disable,
    # --force-recreate and COMPOSE_PROJECT_NAME precedence.
    file.write_text("""services:
  box:
    image: local/tools
    pull_policy: never
    container_name: custom-box
    hostname: boxhost
    working_dir: /tmp/work
    entrypoint: ["/bin/busybox", "sh", "-ec"]
    command: ["echo $(/bin/busybox hostname):$(pwd):$(ulimit -n) >/tmp/work/out && exec /bin/busybox sleep 60"]
    read_only: true
    tmpfs: ["/tmp/work:size=4m,mode=1777"]
    cap_drop: [ALL]
    cap_add: [CHOWN]
    ulimits:
      nofile: {soft: "1024", hard: "2048"}
    healthcheck:
      disable: true
    network_mode: none
    stop_grace_period: 0s
""")
    env_proj = dict(os.environ, COMPOSE_PROJECT_NAME="envproj")
    subprocess.run([binary, "compose", "up", "-d"], env=env_proj, check=True, capture_output=True, timeout=20)
    try:
        rows = json.loads(subprocess.check_output([binary, "compose", "ps", "--json"], env=env_proj, text=True))
        first_id = rows[0]["id"]
        assert rows[0]["name"] == "custom-box"
        deadline = time.monotonic() + 5
        while True:
            chk = subprocess.run([binary, "compose", "exec", "-T", "box", "/bin/busybox", "cat", "/tmp/work/out"],
                                 env=env_proj, capture_output=True, text=True, timeout=5)
            if chk.returncode == 0 and chk.stdout.strip():
                assert chk.stdout.strip() == "boxhost:/tmp/work:1024", chk.stdout
                break
            assert time.monotonic() < deadline
            time.sleep(.05)
        cap_line = subprocess.check_output([binary, "compose", "exec", "-T", "box", "/bin/busybox", "grep", "^CapEff:", "/proc/self/status"],
                                           env=env_proj, text=True).strip()
        assert int(cap_line.split()[1], 16) == 1
        subprocess.run([binary, "compose", "up", "-d", "--force-recreate"], env=env_proj, check=True, capture_output=True, timeout=20)
        recreated = json.loads(subprocess.check_output([binary, "compose", "ps", "--json"], env=env_proj, text=True))[0]["id"]
        assert recreated != first_id
    finally:
        subprocess.run([binary, "compose", "down", "-v"], env=env_proj, check=True, capture_output=True, timeout=20)

    assert not z("ps", "-a").splitlines()[1:]


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        os.environ["XDG_" + key] = str(root / sub)
    os.chdir(root)
    try:
        exercise()
    finally:
        file.write_text(document)
        for project in ("demo", "other"):
            subprocess.run([binary, "compose", "-p", project, "down", "-v", "--remove-orphans"],
                           capture_output=True, timeout=30)
        for bundle in (root / "run/zctr/containers").glob("?" * 32):
            subprocess.run([binary, "rm", "-f", bundle.name], capture_output=True, timeout=15)
        subprocess.run([binary, "volume", "prune"], capture_output=True, timeout=30)
print("Compose health and completion ordering, project ownership, HTTP, persistence, rollback and signals passed")
