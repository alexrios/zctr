"""Acceptance tests for Case 4: dual-stack IPv4/IPv6 named networks (AAAA/NODATA),
--add-host, --host-gateway, Compose extra_hosts and default --no-map-gw isolation."""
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

binary = str(Path(sys.argv[1]).resolve())


def make_env(root):
    env = os.environ.copy()
    for k, sub in (("RUNTIME_DIR", "run"), ("DATA_HOME", "data"), ("CACHE_HOME", "cache"), ("CONFIG_HOME", "config")):
        p = root / sub
        p.mkdir(mode=0o700, parents=True, exist_ok=True)
        env["XDG_" + k] = str(p)
    env.pop("ZCTR_CONFIG", None)
    return env


def z(env, *args, status=0, cwd=None):
    p = subprocess.run([binary, *args], env=env, cwd=cwd, capture_output=True, text=True, timeout=30)
    assert p.returncode == status, (args, p.returncode, p.stdout[-400:], p.stderr[-800:])
    return p.stdout.strip(), p.stderr


def make_base(root, env, tag="local/net46:latest"):
    bb = Path(shutil.which("busybox")).read_bytes()
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        ti = tarfile.TarInfo("bin/busybox")
        ti.size = len(bb)
        ti.mode = 0o755
        tf.addfile(ti, io.BytesIO(bb))
        for link in ("sh", "cat", "sleep", "wget", "httpd", "nslookup", "ip", "nc"):
            sl = tarfile.TarInfo(f"bin/{link}")
            sl.type = tarfile.SYMTYPE
            sl.linkname = "busybox"
            tf.addfile(sl)
        wi = tarfile.TarInfo("www/index.html")
        body = b"dualstack-ok\n"
        wi.size = len(body)
        wi.mode = 0o644
        tf.addfile(wi, io.BytesIO(body))
        for d in ("tmp", "etc"):
            di = tarfile.TarInfo(d)
            di.type = tarfile.DIRTYPE
            di.mode = 0o755
            tf.addfile(di)
    tar_path = root / "base.tar"
    tar_path.write_bytes(buf.getvalue())
    z(env, "import", str(tar_path), tag)


def exercise(root):
    env = make_env(root)
    make_base(root, env)

    # 1. Dual-stack named network (default --ipv6=true) and IPv4-only (--ipv6=false)
    z(env, "network", "create", "--internal", "dual")
    z(env, "network", "create", "--internal", "--ipv6=false", "v4only")
    meta_dual = json.loads(z(env, "network", "inspect", "dual")[0])
    meta_v4 = json.loads(z(env, "network", "inspect", "v4only")[0])
    assert meta_dual["ipv6"] is True and meta_dual["ipv6_subnet"].startswith("fd7a:6374:7200:"), meta_dual
    assert meta_v4["ipv6"] is False and meta_v4["ipv6_subnet"] is None, meta_v4

    srv_id = z(env, "run", "-d", "--name", "ds-srv", "--pull=never", "--userns=single", "--stop-timeout=0",
               "--network=dual", "--network-alias=api6", "local/net46:latest", "httpd", "-f", "-p", "8089", "-h", "/www")[0]
    cli_id = z(env, "run", "-d", "--name", "ds-cli", "--pull=never", "--userns=single", "--stop-timeout=0",
               "--network=dual", "local/net46:latest", "sleep", "60")[0]
    v4_id = z(env, "run", "-d", "--name", "v4-srv", "--pull=never", "--userns=single", "--stop-timeout=0",
              "--network=v4only", "local/net46:latest", "sleep", "60")[0]
    v4_cli = z(env, "run", "-d", "--name", "v4-cli", "--pull=never", "--userns=single", "--stop-timeout=0",
               "--network=v4only", "local/net46:latest", "sleep", "60")[0]
    try:
        dual_after = json.loads(z(env, "network", "inspect", "dual")[0])
        srv_ip6 = [c["ipv6"] for c in dual_after["containers"] if c["name"] == "ds-srv"][0]
        assert srv_ip6.startswith("fd7a:6374:7200:"), dual_after
        # Direct IPv6 HTTP transfer across containers via TUN switch
        out6, _ = z(env, "exec", cli_id, "wget", "-q", "-T", "3", "-O", "-", f"http://[{srv_ip6}]:8089/")
        assert out6 == "dualstack-ok", out6
        # DNS AAAA lookup returns the IPv6 address
        ns_out, _ = z(env, "exec", cli_id, "nslookup", "-type=AAAA", "api6")
        assert srv_ip6 in ns_out, ns_out
        # On IPv4-only network, AAAA returns NODATA (not NXDOMAIN) and no IPv6 address
        v4_after = json.loads(z(env, "network", "inspect", "v4only")[0])
        assert all(c["ipv6"] is None for c in v4_after["containers"]), v4_after
        p_ns = subprocess.run([binary, "exec", v4_cli, "nslookup", "-type=AAAA", "v4-srv"], env=env, capture_output=True, text=True, timeout=10)
        assert "NXDOMAIN" not in p_ns.stdout + p_ns.stderr, p_ns.stdout + p_ns.stderr
    finally:
        for cid in (cli_id, srv_id, v4_cli, v4_id):
            z(env, "rm", "-f", cid)
        z(env, "network", "rm", "dual")
        z(env, "network", "rm", "v4only")

    # 2. Host gateway (--add-host, --host-gateway, Compose extra_hosts) & default --no-map-gw isolation
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.bind(("127.0.0.1", 0))
    srv.listen(8)
    port = srv.getsockname()[1]
    stop = threading.Event()

    def serve_host():
        srv.settimeout(0.2)
        while not stop.is_set():
            try:
                conn, _ = srv.accept()
                conn.settimeout(1.0)
                try:
                    conn.recv(4096)
                except OSError:
                    pass
                conn.sendall(b"HTTP/1.0 200 OK\r\nContent-Length: 7\r\n\r\nhost-ok")
                conn.close()
            except socket.timeout:
                continue
            except OSError:
                break

    th = threading.Thread(target=serve_host, daemon=True)
    th.start()
    try:
        # --add-host literal IP + host-gateway
        hosts_out, _ = z(env, "run", "--rm", "--pull=never", "--userns=single",
                         "--add-host", "custom.local:10.11.12.13",
                         "--add-host", "host.docker.internal:host-gateway",
                         "local/net46:latest", "sh", "-ec",
                         f"cat /etc/hosts; echo ---; wget -q -T 3 -O - http://host.docker.internal:{port}/")
        assert "10.11.12.13\tcustom.local" in hosts_out and "host-ok" in hosts_out, hosts_out

        # --host-gateway shorthand maps both host.docker.internal and host.containers.internal
        hg_out, _ = z(env, "run", "--rm", "--pull=never", "--userns=single", "--host-gateway",
                      "local/net46:latest", "sh", "-ec",
                      f"wget -q -T 3 -O - http://host.containers.internal:{port}/")
        assert hg_out == "host-ok", hg_out

        # Default container WITHOUT --host-gateway keeps --no-map-gw isolation
        p_iso = subprocess.run([binary, "run", "--rm", "--pull=never", "--userns=single",
                                "local/net46:latest", "sh", "-ec",
                                f"gw=$(ip route | awk '/^default/ {{print $3; exit}}'); wget -q -T 1 -O - http://$gw:{port}/"],
                               env=env, capture_output=True, text=True, timeout=15)
        assert p_iso.returncode != 0 and "host-ok" not in p_iso.stdout, (p_iso.returncode, p_iso.stdout, p_iso.stderr)

        # Invalid --add-host rejected
        z(env, "run", "--rm", "--pull=never", "--userns=single", "--add-host", "bad host:1.2.3.4",
          "local/net46:latest", "true", status=125)

        # Compose extra_hosts + enable_ipv6: true
        proj = root / "proj"
        proj.mkdir()
        (proj / "compose.yaml").write_text(f"""networks:
  appnet:
    enable_ipv6: true
services:
  c:
    image: local/net46:latest
    stop_grace_period: 0s
    networks: [appnet]
    extra_hosts:
      - "host.docker.internal:host-gateway"
      - "peer.test=192.0.2.5"
    command: ["sh", "-ec", "cat /etc/hosts; echo ---; wget -q -T 3 -O - http://host.docker.internal:{port}/"]
""")
        z(env, "compose", "-p", "hg", "up", "-d", cwd=proj)
        try:
            import time
            deadline = time.monotonic() + 5
            logs_out = ""
            while time.monotonic() < deadline:
                logs_out, _ = z(env, "compose", "-p", "hg", "logs", "c", cwd=proj)
                if "host-ok" in logs_out:
                    break
                time.sleep(0.1)
            assert "192.0.2.5\tpeer.test" in logs_out and "host-ok" in logs_out, logs_out
            net_meta = json.loads(z(env, "network", "inspect", "hg_appnet")[0])
            assert net_meta["ipv6"] is True, net_meta
        finally:
            z(env, "compose", "-p", "hg", "down", cwd=proj)
    finally:
        stop.set()
        srv.close()
        th.join(timeout=5)
    print("Dual-stack IPv4/IPv6 networks (AAAA/NODATA), --add-host, --host-gateway, extra_hosts and --no-map-gw isolation passed")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
