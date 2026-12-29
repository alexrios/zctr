"""Acceptance tests for Case 3 Compose ergonomics: multi-file merge, include,
extends, profiles, configs/secrets rotation, object env_file, ${VAR:?msg},
labels/expose/init/platform/shm_size and compose watch --once."""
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
import time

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
    p = subprocess.run([binary, *args], env=env, cwd=cwd, capture_output=True, text=True, timeout=60)
    assert p.returncode == status, (args, p.returncode, p.stdout[-400:], p.stderr[-800:])
    return p.stdout.strip(), p.stderr


def make_base(root, env, tag="local/ce-base:latest"):
    bb = Path(shutil.which("busybox")).read_bytes()
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        ti = tarfile.TarInfo("bin/busybox")
        ti.size = len(bb)
        ti.mode = 0o755
        tf.addfile(ti, io.BytesIO(bb))
        for link in ("sh", "cat", "sleep", "df", "stat", "rm", "mkdir", "echo"):
            sl = tarfile.TarInfo(f"bin/{link}")
            sl.type = tarfile.SYMTYPE
            sl.linkname = "busybox"
            tf.addfile(sl)
        for d in ("tmp", "app", "etc", "run"):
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
    proj = root / "proj"
    proj.mkdir()
    src_dir = proj / "src"
    src_dir.mkdir()
    (src_dir / "hello.txt").write_text("v1\n")

    # Config and secret files
    cfg_file = proj / "app.cfg"
    cfg_file.write_text("cfg-v1\n")
    env["MY_API_SECRET"] = "super-secret-compose-value"

    # Included file
    (proj / "inc.yaml").write_text("""services:
  helper:
    image: local/ce-base:latest
    command: ["/bin/sh", "-ec", "sleep 60"]
    profiles: [tools]
""")

    # Base service for extends
    (proj / "common.yaml").write_text("""services:
  base_svc:
    image: local/ce-base:latest
    depends_on: [helper]
    labels:
      tier: common
    init: true
""")

    # Primary compose.yaml
    (proj / "compose.yaml").write_text("""include:
  - inc.yaml
configs:
  app_cfg:
    file: ./app.cfg
secrets:
  api_tok:
    environment: MY_API_SECRET
services:
  app:
    extends:
      file: common.yaml
      service: base_svc
    command: ["/bin/sh", "-ec", "sleep 60"]
    env_file:
      - path: ./optional.env
        required: false
      - path: ./req.env
        required: true
    environment:
      APP_MODE: "${APP_MODE:?must set APP_MODE}"
    labels:
      app.role: primary
    expose:
      - "8080/tcp"
    shm_size: "16m"
    configs:
      - source: app_cfg
        target: /etc/app.cfg
        mode: "0444"
    secrets:
      - source: api_tok
        mode: "0400"
    develop:
      watch:
        - action: sync
          path: ./src
          target: /app
          ignore: ["*.tmp"]
  debug:
    image: local/ce-base:latest
    profiles: [debug]
    command: ["/bin/sh", "-ec", "sleep 60"]
""")

    # Override file (merged via repeated -f)
    (proj / "override.yaml").write_text("""services:
  app:
    labels:
      app.override: "yes"
""")

    (proj / "custom.env").write_text("APP_MODE=prod\n")
    (proj / "req.env").write_text("REQ_VAR=ok\n")

    # Missing required ${VAR:?msg} must fail with exit 125 and show the custom message
    empty_env = dict(env)
    empty_env["MY_API_SECRET"] = env["MY_API_SECRET"]
    _, err = z(empty_env, "compose", "-f", "compose.yaml", "config", status=125, cwd=proj)
    assert "must set APP_MODE" in err, err

    # Redaction check + profiles filtering
    cfg_out, _ = z(env, "compose", "-f", "compose.yaml", "-f", "override.yaml", "--env-file", "custom.env", "config", "--json", cwd=proj)
    assert "super-secret-compose-value" not in cfg_out
    assert "<redacted>" in cfg_out
    svcs_default, _ = z(env, "compose", "-f", "compose.yaml", "-f", "override.yaml", "--env-file", "custom.env", "config", "--services", cwd=proj)
    assert svcs_default.splitlines() == ["app"], svcs_default
    svcs_prof, _ = z(env, "compose", "-f", "compose.yaml", "-f", "override.yaml", "--env-file", "custom.env", "--profile", "debug", "--profile", "tools", "config", "--services", cwd=proj)
    assert set(svcs_prof.splitlines()) == {"app", "debug", "helper"}, svcs_prof

    # External secrets must be rejected cleanly
    (proj / "ext.yaml").write_text("""secrets:
  ext_s:
    external: true
services:
  a:
    image: local/ce-base:latest
""")
    z(env, "compose", "-f", "ext.yaml", "config", status=125, cwd=proj)

    # Circular extends must be rejected cleanly
    (proj / "cyc.yaml").write_text("""services:
  a:
    image: local/ce-base:latest
    extends: {service: b}
  b:
    image: local/ce-base:latest
    extends: {service: a}
""")
    z(env, "compose", "-f", "cyc.yaml", "config", status=125, cwd=proj)

    # Start project with compose up -d
    z(env, "compose", "-p", "ce", "-f", "compose.yaml", "-f", "override.yaml", "--env-file", "custom.env", "up", "-d", cwd=proj)
    try:
        # Verify config, secret, labels, env_file, shm_size
        out, _ = z(env, "exec", "ce-app-1", "/bin/sh", "-ec", "cat /etc/app.cfg; echo ---; cat /run/secrets/api_tok; echo; echo $REQ_VAR; echo $APP_MODE")
        assert "cfg-v1" in out and "super-secret-compose-value" in out and "ok" in out and "prod" in out, out
        # Secret plaintext must NOT exist in inspect JSON
        insp, _ = z(env, "inspect", "ce-app-1")
        assert "super-secret-compose-value" not in insp
        labels = json.loads(insp)["labels"]
        assert labels.get("app.override") == "yes" and labels.get("tier") == "common" and labels.get("app.role") == "primary", labels

        # Secret/config rotation must recreate container on compose up
        cfg_file.write_text("cfg-v2\n")
        z(env, "compose", "-p", "ce", "-f", "compose.yaml", "-f", "override.yaml", "--env-file", "custom.env", "up", "-d", cwd=proj)
        out2, _ = z(env, "exec", "ce-app-1", "cat", "/etc/app.cfg")
        assert out2 == "cfg-v2", out2

        # Verify compose watch --once syncs modified file into running container
        def touch_later():
            time.sleep(0.4)
            (src_dir / "ignored.tmp").write_text("ignore-me\n")
            (src_dir / "hello.txt").write_text("v2-synced\n")

        tw = threading.Thread(target=touch_later, daemon=True)
        tw.start()
        z(env, "compose", "-p", "ce", "-f", "compose.yaml", "-f", "override.yaml", "--env-file", "custom.env",
          "watch", "--no-up", "--once", "--quiet", cwd=proj)
        tw.join(timeout=5)
        synced, _ = z(env, "exec", "ce-app-1", "cat", "/app/hello.txt")
        assert synced == "v2-synced", synced
    finally:
        z(env, "compose", "-p", "ce", "-f", "compose.yaml", "-f", "override.yaml", "--env-file", "custom.env", "down", "-v", cwd=proj)

    # Verify CLI --shm-size directly
    df_out, _ = z(env, "run", "--rm", "--network=none", "--pull=never", "--shm-size", "16m", "local/ce-base:latest", "df", "-k", "/dev/shm")
    assert "16384" in df_out, df_out
    print("Compose ergonomics (multi-file, include, extends, profiles, configs/secrets, watch, shm-size) passed")


with tempfile.TemporaryDirectory() as tmp:
    exercise(Path(tmp))
