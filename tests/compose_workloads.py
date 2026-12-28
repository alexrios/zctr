"""Opt-in real app, PostgreSQL and Redis project. All published traffic is loopback."""
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())
document = """
name: example
services:
  app:
    build: ./app
    environment:
      PGPASSWORD: $ZCTR_PG_PASSWORD
    ports: ["127.0.0.1::8080"]
    depends_on:
      db: {condition: service_healthy}
      cache: {condition: service_healthy}
    networks: [default, private]
    healthcheck:
      test: ["CMD", "/app/busybox", "wget", "-qO-", "http://127.0.0.1:8080/"]
      interval: 500ms
      retries: 12
  db:
    image: postgres:17
    environment:
      POSTGRES_PASSWORD: $ZCTR_PG_PASSWORD
    volumes: [pgdata:/var/lib/postgresql/data]
    networks: [private]
    healthcheck:
      test: ["CMD", "pg_isready", "-h", "127.0.0.1", "-U", "postgres"]
      interval: 500ms
      retries: 100
  cache:
    image: redis:alpine
    command: ["redis-server", "--appendonly", "yes", "--appendfsync", "always"]
    volumes: [redisdata:/data]
    networks: [private]
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 500ms
      retries: 30
volumes:
  pgdata:
  redisdata:
networks:
  private:
    internal: true
"""
script = r"""set -eu
export PGHOST=db PGUSER=postgres PGDATABASE=postgres PGCONNECT_TIMEOUT=5
psql -v ON_ERROR_STOP=1 -c 'CREATE TABLE IF NOT EXISTS visits (id serial); INSERT INTO visits DEFAULT VALUES;'
sql=$(psql -At -v ON_ERROR_STOP=1 -c 'SELECT count(*) FROM visits;')
exec 3<>/dev/tcp/cache/6379
printf 'INCR visits\r\n' >&3
IFS=$'\r' read -r reply <&3
exec 3>&-
test "$reply" = ":$sql"
echo "PostgreSQL $sql Redis$reply" | tee /app/index.html
exec /app/busybox httpd -f -p 8080 -h /app
"""


def z(*args):
    p = subprocess.run([binary, *args], text=True, capture_output=True, timeout=300)
    if p.returncode:
        raise AssertionError((args[:2], p.returncode, p.stderr[-1500:]))
    return p.stdout.strip()


def compose(*args):
    return z("compose", *args)


def check(count):
    rows = json.loads(compose("ps", "--json"))
    assert len(rows) == 3 and all(row["health"] == "healthy" for row in rows), rows
    by_name = {row["service"]: row for row in rows}
    assert not by_name["db"]["ports"] and not by_name["cache"]["ports"]
    port = by_name["app"]["ports"][0]
    assert port["host_ip"] == "127.0.0.1"
    expected = f"PostgreSQL {count} Redis:{count}"
    connection = http.client.HTTPConnection("127.0.0.1", port["host_port"], timeout=3)
    connection.request("GET", "/")
    response = connection.getresponse()
    assert response.status == 200 and response.read().decode().strip() == expected
    connection.close()
    assert expected in compose("logs", "app")
    assert compose("exec", "-T", "cache", "redis-cli", "get", "visits") == str(count)
    assert compose("exec", "-T", "db", "psql", "-U", "postgres", "-At", "-c",
                   "SELECT count(*) FROM visits") == str(count)
    print(f"HTTP 200 on 127.0.0.1:{port['host_port']}, {expected}, three healthy services", flush=True)
    return set(row["id"] for row in rows)


def exercise(root):
    os.chdir(root)
    Path(".env").write_text("ZCTR_PG_PASSWORD=disposable-postgres-password\n")
    Path(".env").chmod(0o600)
    Path("compose.yml").write_text(document)
    app = Path("app")
    app.mkdir()
    (app / "Containerfile").write_text("""FROM postgres:17
COPY --chmod=755 busybox /app/busybox
COPY start.sh /app/start.sh
ENTRYPOINT ["/bin/bash", "/app/start.sh"]
""")
    (app / "start.sh").write_text(script)
    shutil.copyfile(shutil.which("busybox"), app / "busybox")
    assert "disposable-postgres-password" not in compose("config")
    compose("pull")
    compose("build")
    try:
        compose("up", "--wait")
        ids = check(1)
        compose("restart")
        compose("up", "--wait")
        assert ids == check(2)
        compose("stop")
        compose("start")
        compose("up", "--wait")
        assert ids == check(3)
        compose("down")
        assert not compose("ps", "-q") and not z("network", "ls", "-q")
        assert {"example_pgdata", "example_redisdata"} <= set(z("volume", "ls", "-q").splitlines())
        compose("up", "--wait")
        assert ids.isdisjoint(check(4))
    finally:
        compose("down", "-v", "--remove-orphans")
    assert not z("volume", "ls", "-q") and not z("network", "ls", "-q")
    assert not list((root / "run/zctr/containers").iterdir())
    assert not list((root / "data/zctr/containers").iterdir())
    assert str(root) not in Path("/proc/self/mountinfo").read_text()


if "NoNewPrivs:\t1" in Path("/proc/self/status").read_text():
    raise SystemExit("Run the Compose service suite from a session that permits the installed map helpers.")
with tempfile.TemporaryDirectory() as directory:
    location = Path(directory)
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        os.environ["XDG_" + key] = str(location / sub)
    try:
        exercise(location)
    finally:
        for bundle in (location / "run/zctr/containers").glob("?" * 32):
            subprocess.run([binary, "rm", "-f", bundle.name], capture_output=True, timeout=15)
        subprocess.run([binary, "volume", "prune"], capture_output=True, timeout=60)
print("F: private network, service DNS, health ordering, SQL, Redis, HTTP, logs, persistence and teardown passed")
