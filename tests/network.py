"""Exercise published loopback TCP/UDP ports using an isolated Alpine cache."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time

binary, image = sys.argv[1:]


def run(*args):
    return subprocess.check_output([binary, *args], timeout=20, text=True).strip()


def address(cid, port):
    host, number = run("port", cid, port).rsplit(":", 1)
    assert host == "127.0.0.1"
    return host, int(number)


def check(port, protocol, payload):
    deadline = time.monotonic() + 5
    while True:
        try:
            with socket.socket(socket.AF_INET, protocol) as sock:
                sock.settimeout(.5)
                sock.connect(port)
                sock.sendall(payload)
                assert sock.recv(64) == payload
            return
        except (TimeoutError, ConnectionRefusedError, ConnectionResetError):
            assert time.monotonic() < deadline, port
            time.sleep(.01)


dad = Path("/proc/sys/net/ipv6/conf/default/accept_dad")
original = dad.read_text() if dad.exists() else None
addresses = run("run", "--pull=never", "--rm", image, "sh", "-ec",
                "if test -r /proc/net/if_inet6; then cat /proc/net/if_inet6; fi")
for line in addresses.splitlines():
    assert not int(line.split()[4], 16) & 0x40, "pasta handed out a tentative IPv6 address"
assert not original or dad.read_text() == original
isolated = run("run", "--pull=never", "--rm", "--network=none", image, "cat", "/proc/net/dev")
assert [line.split(":")[0].strip() for line in isolated.splitlines()[2:]] == ["lo"]
host = run("run", "--pull=never", "--rm", "--network=host", image, "readlink", "/proc/self/ns/net")
assert host == os.readlink("/proc/self/ns/net")
cid = run("run", "--pull=never", "-d", "-p", "127.0.0.1::15001/tcp", "-p", "15002/udp",
          image, "sh", "-ec", "nc -l -p 15002 -u -e /bin/cat & exec nc -lk -p 15001 -e /bin/cat")
try:
    ports = json.loads(run("port", cid, "--json"))
    assert len(ports) == 2 and all(p["host_port"] > 0 for p in ports)
    tcp = address(cid, "15001")
    udp = address(cid, "15002/udp")
    bundle = Path(os.environ["XDG_RUNTIME_DIR"]) / "zctr/containers" / cid
    helper = Path("/proc") / (bundle / "pasta.pid").read_text().strip()
    assert helper.exists()
    assert run("exec", cid, "readlink", "/proc/self/ns/net") != host
    check(tcp, socket.SOCK_STREAM, b"tcp-echo\n")
    check(udp, socket.SOCK_DGRAM, b"udp-echo\n")
    collision = subprocess.run([binary, "run", "--pull=never", "--rm", "-p",
                                f"{tcp[1]}:15001", image, "true"], capture_output=True, timeout=10)
    assert collision.returncode == 125, collision
finally:
    run("rm", "-f", cid)
assert not helper.exists()
assert not bundle.exists()
print("Pasta namespaces, TCP, UDP, dynamic ports, collision and cleanup passed")


name = "udp-private"
run("network", "create", "--internal", name)
try:
    cid = run("run", "-d", "--pull=never", "--network", name, "--network-alias", "echopeer",
              image, "nc", "-l", "-p", "15002", "-u", "-e", "/bin/cat")
    try:
        assert run("run", "--rm", "--network", name, "--pull=never", image, "sh", "-ec",
                   "echo udp-via-dns | nc -u -w 2 echopeer 15002 | head -n 1") == "udp-via-dns"
    finally:
        run("rm", "-f", cid)
finally:
    run("network", "rm", name)
print("Named internal network UDP echo through DNS passed")
