"""Verify Docker shim compatibility views and verbatim Kind v0.33.0 Go templates."""
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

binary = str(Path(sys.argv[1]).resolve())


def run(exe, env, *args, code=0):
    p = subprocess.run([exe, *args], env=env, capture_output=True, text=True, timeout=30)
    assert p.returncode == code, (args, p.returncode, p.stdout[-400:], p.stderr[-400:])
    return p.stdout.strip(), p.stderr.strip()


def make_env(root):
    env = os.environ.copy()
    env["HOME"] = str(root / "home")
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        env["XDG_" + key] = str(root / sub)
    (root / "home").mkdir(parents=True, exist_ok=True)
    env.pop("ZCTR_CONFIG", None)
    return env


def import_base(exe, env, root):
    fs = root / "base.tar"
    data = Path(shutil.which("busybox")).read_bytes()
    with tarfile.open(fs, "w") as tar:
        ti = tarfile.TarInfo("bin/busybox")
        ti.size = len(data)
        ti.mode = 0o755
        tar.addfile(ti, io.BytesIO(data))
        li = tarfile.TarInfo("bin/sh")
        li.type = tarfile.SYMTYPE
        li.linkname = "busybox"
        tar.addfile(li)
    run(exe, env, "import", str(fs), "local/compat:v1")


def exercise(root):
    env = make_env(root)
    shim = root / "docker"
    shim.symlink_to(binary)
    d = lambda *args, code=0: run(str(shim), env, *args, code=code)
    z = lambda *args, code=0: run(binary, env, *args, code=code)

    import_base(binary, env, root)

    # 1. docker info JSON & templates
    info = json.loads(d("info", "--format", "{{json .}}")[0])
    assert info["ID"] == "zctr" and info["OSType"] == "linux", info
    assert info["Driver"] == "overlayfs" and info["CgroupVersion"] in ("1", "2"), info
    assert info["NCPU"] >= 1 and info["MemTotal"] > 0, info
    for opt in ("name=seccomp,profile=default", "name=userns", "name=rootless", "name=cgroupns"):
        assert opt in info["SecurityOptions"], info["SecurityOptions"]
    sec_raw, _ = d("info", "--format", "'{{json .SecurityOptions}}'")
    assert sec_raw.startswith("'") and sec_raw.endswith("'"), sec_raw
    assert json.loads(sec_raw[1:-1]) == info["SecurityOptions"]
    assert json.loads(d("info", "--format", "{{json .DriverStatus }}")[0]) == []

    # 2. docker context inspect
    ctx_host, _ = d("context", "inspect", "--format", '{{ (index .Endpoints "docker").Host }}', "default")
    assert ctx_host == "unix:///var/run/docker.sock", ctx_host

    # 3. docker network inspect/create/ls
    assert d("network", "inspect", "bridge", "-f", '{{ index .Options "com.docker.network.driver.mtu" }}')[0] == "1500"
    _, nerr = d("network", "inspect", "missing-net", code=1)
    assert "Error: No such network: missing-net" in nerr, nerr
    d("network", "create", "-d=bridge",
      "-o", "com.docker.network.bridge.enable_ip_masquerade=true",
      "-o", "com.docker.network.driver.mtu=1450",
      "--label", "env=ci",
      "--label", "owner=test",
      "--ipv6", "--subnet", "fc00:f853:ccd:e793::/64", "kind")
    net_id, _ = d("network", "ls", "--filter=name=^kind$", "--format={{.ID}}")
    assert len(net_id) == 32, net_id
    assert d("network", "ls", "--filter", "label=env=ci", "-q")[0] == "kind"
    assert d("network", "ls", "--filter", "label=owner", "-q")[0] == "kind"
    assert d("network", "ls", "--filter", "label=env=other", "-q")[0] == ""
    net_row, _ = d("network", "ls", "--filter", "driver=bridge", "--format", "{{.Name}}\\t{{.Driver}}\\t{{.Scope}}")
    assert net_row == "kind\tbridge\tlocal", net_row
    ninfo = json.loads(d("network", "inspect", "kind")[0])
    assert isinstance(ninfo, list) and ninfo[0]["Name"] == "kind" and ninfo[0]["EnableIPv6"] is True
    assert ninfo[0]["Labels"] == {"env": "ci", "owner": "test"}, ninfo[0]
    assert d("network", "inspect", "kind", "-f", '{{ index .Options "com.docker.network.driver.mtu" }}')[0] == "1450"
    subnets, _ = d("network", "inspect", "kind", "-f", '{{range (index (index . "IPAM") "Config")}}{{index . "Subnet"}} {{end}}')
    assert "10.231." in subnets and "fd7a:6374:7200:" in subnets, subnets

    # 3b. docker version --format Go templates and JSON
    ver_json = json.loads(d("version", "--format", "{{json .}}")[0])
    assert ver_json["version"] and ver_json["os"] == "linux", ver_json
    assert d("version", "--format", "{{.Server.Version}}")[0] == ver_json["version"]
    assert d("version", "--format", "{{.Client.APIVersion}}")[0] == "1.47"

    # 4. docker image inspect / inspect --type=image
    img_arr = json.loads(d("inspect", "--type=image", "local/compat:v1")[0])
    assert isinstance(img_arr, list) and img_arr[0]["Id"].startswith("sha256:"), img_arr
    assert "local/compat:v1" in img_arr[0]["RepoTags"], img_arr
    assert "Config" in img_arr[0] and isinstance(img_arr[0]["Config"], dict), img_arr[0]
    assert d("image", "inspect", "-f", "{{ .Id }}", "local/compat:v1")[0] == img_arr[0]["Id"]
    assert d("image", "inspect", "--format", "{{json .Config.Env}}", "local/compat:v1")[0] == json.dumps(img_arr[0]["Config"]["Env"])

    # Native zctr image inspect remains object, not array
    native_img = json.loads(z("image", "inspect", "local/compat:v1")[0])
    assert isinstance(native_img, dict) and "digest" in native_img, native_img

    # 5. docker save defaults to --format=docker with manifest.json + repositories
    tar_path = root / "saved.tar"
    d("save", "-o", str(tar_path), "local/compat:v1")
    with tarfile.open(tar_path) as tf:
        names = tf.getnames()
        assert "manifest.json" in names and "repositories" in names, names
        manifest = json.loads(tf.extractfile("manifest.json").read())
        assert manifest[0]["RepoTags"] == ["local/compat:v1"], manifest
        repos = json.loads(tf.extractfile("repositories").read())
        assert "local/compat" in repos and "v1" in repos["local/compat"], repos

    # 6. Container inspect, ps templates, host-IP ephemeral port, anonymous volume + rm -fv
    nnp_active = "NoNewPrivs:\t1" in Path("/proc/self/status").read_text()
    can_private = (
        not nnp_active
        and Path("/usr/bin/newuidmap").exists()
        and Path("/usr/bin/newgidmap").exists()
    )
    if not can_private:
        _, herr = d("create", "--userns=host", "--pull=never", "local/compat:v1", "/bin/busybox", "true", code=125)
        assert "MapHelpersBlockedByNoNewPrivileges" in herr, herr
    userns_flag = "--userns=host" if can_private else "--userns=single"
    cid = ""
    try:
        cid, _ = d("create", "--name", "probe-cp",
                   "--net", "kind",
                   "--publish=127.0.0.1:6443/TCP",
                   "--label", "io.x-k8s.kind.cluster=probe",
                   "--label", "io.x-k8s.kind.role=control-plane",
                   userns_flag,
                   "--volume", "/var",
                   "--pull=never",
                   "local/compat:v1", "/bin/busybox", "sleep", "30")
        assert d("ps", "-a", "--filter", "label=io.x-k8s.kind.cluster=probe", "--format", "{{.Names}}")[0] == "probe-cp"
        assert d("ps", "-a", "--filter", "label=io.x-k8s.kind.cluster", "--format", '{{.Label "io.x-k8s.kind.cluster"}}')[0] == "probe"
        ports_col, _ = d("ps", "-a", "--filter", "name=probe-cp", "--format", "{{.Ports}}")
        assert "127.0.0.1:" in ports_col and "->6443/tcp" in ports_col, ports_col

        carr = json.loads(d("inspect", "probe-cp")[0])
        assert isinstance(carr, list) and carr[0]["Id"] == cid and carr[0]["Name"] == "/probe-cp"
        assert d("inspect", "--format", '{{ index .Config.Labels "io.x-k8s.kind.role"}}', "probe-cp")[0] == "control-plane"
        addrs, _ = d("inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}},{{.GlobalIPv6Address}}{{end}}", "probe-cp")
        assert addrs.startswith("10.231.") and ",fd7a:6374:7200:" in addrs, addrs
        hp, _ = d("inspect", "-f", '{{ with (index (index .NetworkSettings.Ports "6443/tcp") 0) }}{{ printf "%s\t%s" .HostIp .HostPort }}{{ end }}', "probe-cp")
        ip_part, port_part = hp.split("\t")
        assert ip_part == "127.0.0.1" and int(port_part) > 0, hp
        ports_json = json.loads(d("inspect", "-f", "{{ json .NetworkSettings.Ports }}", "probe-cp")[0])
        assert ports_json["6443/tcp"][0]["HostIp"] == "127.0.0.1", ports_json

        # Native zctr inspect remains single object
        native_c = json.loads(z("inspect", "probe-cp")[0])
        assert isinstance(native_c, dict) and native_c["id"] == cid, native_c

        # docker rm -f -v cleans container and anonymous volume
        d("rm", "-f", "-v", "probe-cp")
        cid = ""
        assert z("ps", "-aq")[0] == ""
        assert z("volume", "ls", "-q")[0] == ""

        # docker run --init and --security-opt no-new-privileges (plus =true / :true)
        if can_private:
            d("run", "--rm", "--network=none", "--init", "--security-opt", "no-new-privileges",
              "--userns=single", "--pull=never", "local/compat:v1", "/bin/busybox", "true")
            d("run", "--rm", "--network=none", "--init=true", "--security-opt", "no-new-privileges:true",
              "--userns=single", "--pull=never", "local/compat:v1", "/bin/busybox", "true")
            d("run", "--rm", "--network=none", "--security-opt", "no-new-privileges=true",
              "--userns=single", "--pull=never", "local/compat:v1", "/bin/busybox", "true")
            d("run", "--rm", "--network=none", "--security-opt", "no-new-privileges=false",
              "--userns=single", "--pull=never", "local/compat:v1", "/bin/busybox", "true", code=125)
    finally:
        if cid:
            subprocess.run([binary, "rm", "-f", "-v", cid], env=env, capture_output=True, timeout=15)
        subprocess.run([binary, "network", "rm", "kind"], env=env, capture_output=True, timeout=15)

    print("Docker shim views, Go templates, network flags, docker save and rm -fv passed")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
