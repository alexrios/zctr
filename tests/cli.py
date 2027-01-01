"""Public help, completion, structured output, filters and run precedence."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

binary = str(Path(sys.argv[1]).resolve())


def run(*args, code=0):
    p = subprocess.run([binary, *args], capture_output=True, text=True, timeout=20)
    assert p.returncode == code, (args[:2], p.returncode, p.stderr[-800:])
    return p


def out(*args):
    return run(*args).stdout.strip()


def get(*args):
    return json.loads(out(*args))


def commands(text):
    return [line.split()[0] for line in text.split("\nCommands:\n")[-1].splitlines()
            if line.startswith("  ")]


def discovery():
    top = out("--help")
    assert top == out("help") and "GLOBAL OPTIONS" in top
    assert "__watch" not in top and len(commands(top)) >= 40
    for name in commands(top):
        help_text = out(name, "--help")
        assert help_text.startswith("Usage: zctr " + name), name
        if "\nCommands:\n" in help_text:
            for sub in commands(help_text):
                assert out(name, sub, "--help").startswith("Usage: zctr " + name + " " + sub)
    assert out("compose", "-f", "missing.yml", "-p", "test", "up", "--help") == out("help", "compose", "up")
    assert out("help", "image", "ls") == out("image", "ls", "--help")
    assert out("--version") == out("version")
    assert get("version", "--json")["zig"] and get("version", "--json")["os"] == "linux"
    assert "commands" not in out("help", "healthcheck", "run").lower()
    for shell in ("bash", "zsh", "fish"):
        script = out("completion", shell)
        assert "compose" in script and "__watch" not in script
        if shutil.which(shell):
            subprocess.run([shell, "-n"], input=script, text=True, check=True, timeout=10)
        if shell == "bash":
            result = subprocess.check_output(["bash", "--norc", "-c", script + """
COMP_WORDS=(zctr compose do)
COMP_CWORD=2
_zctr
printf '%s' "$COMPREPLY"
"""], text=True, timeout=10)
            assert result == "down", result
        if shell == "fish" and shutil.which(shell):
            result = subprocess.check_output(["fish", "--no-config", "-c", script +
                                              "\ncomplete -C 'zctr volume cr'"], text=True, timeout=10)
            assert result.strip() == "create", result
    failure = run("--debug", "--diagnostics=json", "inspect", "missing", code=125)
    records = [json.loads(line) for line in failure.stderr.splitlines()]
    assert records[0]["level"] == "debug" and records[-1]["error"] == "ContainerNotFound"
    assert records[-1]["exit_code"] == 125 and "missing" not in failure.stderr
    run("--diagnostics=json", "ps", "--filter=unsupported=value", code=125)
    run("volume", "ls", "--json", "-q", code=125)
    run("images", "--sort=id", code=125)
    assert get("images", "--json") == get("container", "ls", "--json") == get("volume", "ls", "--json") == []


def settings(root):
    context = root / "ctx"
    context.mkdir()
    shutil.copyfile(shutil.which("busybox"), context / "busybox")
    (context / "Containerfile").write_text("""FROM scratch
COPY --chmod=755 busybox /bin/busybox
ENV A=image B=image C=image D=image
ENTRYPOINT ["/bin/busybox"]
CMD ["sleep","60"]
""")
    image = run("--quiet", "image", "build", "-t", "local/cli", context)
    assert image.stdout.startswith("sha256:") and not image.stderr
    out("image", "tag", "local/cli", "local/second")
    assert out("image", "ls", "--filter=name=second", "-q") == image.stdout.strip()
    assert out("--quiet", "images").splitlines() == [image.stdout.strip()] * 2
    rows = get("images", "--json", "--sort", "-name", "--filter", "digest=" + image.stdout[:16])
    assert len(rows) == 2 and "/second:" in rows[0]["reference"] and rows[1]["layers"] == 1
    config = Path(out("config", "path"))
    assert config == root / "config/zctr/config.json"
    config.parent.mkdir(parents=True, exist_ok=True)
    config.write_text(json.dumps(dict(network="none", pull="never", hostname="configured",
                                     env=["B=config", "C=config", "D=private-value"],
                                     workdir="/tmp", log_max_files=2, log_max_size="2KiB",
                                     stop_timeout=0)))
    config.chmod(0o600)
    assert get("config", "show")["env"][-1] == "D=<redacted>"
    assert get("config", "show")["userns"] == "auto"
    userns_cfg = root / "userns-config.json"
    userns_cfg.write_text('{"userns":"keep-id"}')
    userns_cfg.chmod(0o600)
    assert get("--config", userns_cfg, "config", "show")["userns"] == "keep-id"
    bad_userns = root / "bad-userns.json"
    bad_userns.write_text('{"userns":"invalid"}')
    bad_userns.chmod(0o600)
    run("--config", bad_userns, "config", "show", code=125)
    env = root / "environment"
    env.write_text("C=file\nD=file\n")
    check = 'echo "$A:$B:$C:$D:$PWD:$(/bin/busybox hostname):$1"'
    result = run("--debug", "container", "run", "--rm", "-e", "D=cli", "--env-file", env,
                 "local/cli", "sh", "-ec", check, "probe", "--help")
    assert result.stdout.strip() == "image:config:file:cli:/tmp:configured:--help", result
    assert "private-value" not in result.stderr and "D=cli" not in result.stderr
    assert out("run", "--rm", "-w", "/", "-h", "custom", "local/cli", "sh", "-ec", check,
               "probe", "--debug") == "image:config:config:private-value:/:custom:--debug"
    run("run", "--rm", "missing-image", code=125)
    other = root / "other.json"
    other.write_text('{"unexpected":true}')
    os.environ["ZCTR_CONFIG"] = str(other)
    assert out("config", "path") == str(other)
    run("config", "show", code=125)
    assert get("--config", config, "config", "show")["network"] == "none"
    del os.environ["ZCTR_CONFIG"]
    other.write_text("{}")
    other.chmod(0o666)
    err = run("--config", other, "--diagnostics=json", "config", "show", code=125)
    assert json.loads(err.stderr)["error"] == "UnsafeConfig"
    a = out("create", "--name", "alpha", "-v", "persist:/data", "local/cli")
    b = out("container", "create", "--name", "beta", "local/cli")
    shutil.rmtree(root / "run/zctr/containers" / a)
    assert get("inspect", a)["name"] == "alpha"
    hex_name = "a" * 32
    out("rename", b, hex_name)
    assert get("inspect", hex_name)["id"] == b
    out("rename", hex_name, "beta")
    run("inspect", hex_name, code=125)
    assert out("ps", "-aq", "--sort=-name").splitlines() == [b, a]
    assert out("--quiet", "container", "ls", "-a", "--filter", "id=" + a[:8]) == a
    assert out("ps", "--filter=status=created", "-q", "--filter=name=bet") == b
    assert get("inspect", a)["network"] == "none"
    out("volume", "create", "orphan")
    assert out("volume", "ls", "--filter=dangling=true", "-q") == "orphan"
    assert get("volume", "ls", "--sort=-references", "--json")[0] == {"name": "persist", "references": 1}
    config.write_text('{"unexpected":"invalid"}')
    out("container", "start", a)
    assert out("container", "exec", "alpha", "/bin/busybox", "hostname") == "configured"
    assert get("ps", "--json", "--filter", "image=cli")[0]["status"] == "running"
    out("stop", "alpha")
    assert get("ps", "--json", "--filter=status=stopped")[0]["id"] == a
    out("container", "rm", "alpha")
    out("rm", b)
    out("volume", "prune")
    assert not out("volume", "ls", "-q")


def kind_compat(root):
    (root / "config/zctr/config.json").unlink(missing_ok=True)
    short = out("version", "--short")
    assert short.startswith("zctr version ") and len(short.split()) == 3, short

    for fmt in ("{{json .}}", "json"):
        info = get("info", "--format", fmt)
        assert info["CgroupVersion"] in ("1", "2"), info
        assert info["Driver"] == "overlayfs", info
        assert "name=rootless" in info["SecurityOptions"], info
        assert info["host"]["cgroupVersion"] in ("v1", "v2"), info
        assert info["host"]["security"]["rootless"] is True, info

    cg_v = out("info", "--format", "{{.CgroupVersion}}")
    host_cg_v = out("info", "--format", "{{.Host.CgroupVersion}}")
    assert (cg_v, host_cg_v) in (("2", "v2"), ("1", "v1")), (cg_v, host_cg_v)
    run("info", "--format", "{{unknown .CgroupVersion}}", code=125)
    run("info", "--json", "--format", "{{.CgroupVersion}}", code=125)

    labeled = out("create", "--name", "kind-node", "--network=none", "--pull=never", "-l", "io.x-k8s.kind.cluster=demo", "local/cli")
    try:
        assert out("ps", "-a", "--filter", "label=io.x-k8s.kind.cluster", "--format", '{{.Label "io.x-k8s.kind.cluster"}}') == "demo"
        assert out("ps", "-a", "--filter", "label=io.x-k8s.kind.cluster=demo", "--format", '{{index .Labels "io.x-k8s.kind.cluster"}}') == "demo"
        assert out("ps", "-a", "--filter", "label=io.x-k8s.kind.cluster=demo", "--format", "{{.Names}}") == "kind-node"
        assert out("ps", "-a", "--filter", "name=kind-node", "--format", "{{.ID}}\\t{{.Status}}") == f"{labeled}\tcreated"
        assert get("ps", "-a", "--filter", "name=kind-node", "--format", "{{json .}}")[0]["id"] == labeled
        run("ps", "-a", "--format", "{{unknown .ID}}", code=125)

        shim_dir = root / "shims"
        shim_dir.mkdir(exist_ok=True)
        for name in ("docker", "podman", "nerdctl"):
            shim = shim_dir / name
            if not shim.exists():
                shim.symlink_to(binary)
            ver = subprocess.run([str(shim), "--version"], capture_output=True, text=True, timeout=15)
            assert ver.returncode == 0, (name, ver.stderr)
            if name == "podman":
                assert len(ver.stdout.strip().split()) == 3 and ver.stdout.startswith("zctr version "), ver.stdout
            else:
                assert ver.stdout.strip() == out("version"), (name, ver.stdout)
            inf = subprocess.run([str(shim), "info", "--format", "json" if name == "podman" else "{{json .}}"],
                                 capture_output=True, text=True, timeout=15)
            assert inf.returncode == 0 and json.loads(inf.stdout)["Driver"] == "overlayfs", (name, inf.stderr)
            ps_fmt = '{{index .Labels "io.x-k8s.kind.cluster"}}' if name == "podman" else '{{.Label "io.x-k8s.kind.cluster"}}'
            ps = subprocess.run([str(shim), "ps", "-a", "--filter", "label=io.x-k8s.kind.cluster", "--format", ps_fmt],
                                capture_output=True, text=True, timeout=15)
            assert ps.returncode == 0 and ps.stdout.strip() == "demo", (name, ps.stdout, ps.stderr)
    finally:
        out("rm", labeled)


with tempfile.TemporaryDirectory() as tmp:
    location = Path(tmp)
    for key, sub in (("RUNTIME_DIR", "run"), ("CONFIG_HOME", "config"),
                     ("DATA_HOME", "data"), ("CACHE_HOME", "cache")):
        os.environ["XDG_" + key] = str(location / sub)
    os.environ.pop("ZCTR_CONFIG", None)
    try:
        discovery()
        settings(location)
        kind_compat(location)
    finally:
        for bundle in (location / "run/zctr/containers").glob("?" * 32):
            subprocess.run([binary, "rm", "-f", bundle.name], capture_output=True, timeout=15)
        subprocess.run([binary, "volume", "prune"], capture_output=True, timeout=30)
print("CLI help, completion, aliases, filters, sorting, JSON diagnostics and configuration precedence passed")
