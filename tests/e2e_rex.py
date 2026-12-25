"""Run rex-atuin E2E tests against a disposable local Rex server (Python 3.9+)."""

import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def run(root, binary, fixture):
    endpoint = f"unix://{root}/rex.sock"
    config = root / "config/rex/init.lua"
    config.parent.mkdir(parents=True)
    config.write_text("-- Empty disposable Rex E2E configuration.\n")
    (root / "bin").mkdir()
    env = {
        "HOME": str(root),
        "REX_TEST_SOCKET": str(root / "rex.sock"),
        "PATH": f"{root}/bin:{os.environ.get('PATH', os.defpath)}",
        "SHELL": "/bin/sh",
        "TMPDIR": str(root),
        "LC_ALL": "C",
    }
    for name in ("CONFIG", "CACHE", "DATA", "STATE", "RUNTIME"):
        directory = root / name.lower()
        directory.mkdir(mode=0o700, exist_ok=True)
        env[f"XDG_{name}_HOME" if name != "RUNTIME" else "XDG_RUNTIME_DIR"] = str(directory)

    cli = [binary, "--server", endpoint, "--autostart=false", "--timeout=20s"]
    shim = root / "bin/rex"
    guard = shlex.quote(str(root / "rex.sock"))
    shim.write_text(f'#!/bin/sh\n[ -S {guard} ] || exit 4\nexec {shlex.join(cli)} "$@"\n')
    shim.chmod(0o700)

    def request(*args, check=True):
        return subprocess.run(
            [*cli, *args], env=env, cwd=root, check=check, text=True,
            stdin=subprocess.DEVNULL, capture_output=True, timeout=8,
        )

    def require_unreachable():
        result = request("whoami", "--json", check=False)
        if result.returncode == 0 or endpoint.removeprefix("unix://") not in result.stderr:
            raise RuntimeError("Rex did not refuse the missing fixture endpoint")

    require_unreachable()
    server_env = dict(env, PATH="/usr/bin:/bin")
    # Extra variables for the server alone (a JSON object), e.g. to start it the way
    # a Rex server started from inside an agent's shell would be.
    server_env.update(json.loads(os.environ.get("REX_E2E_SERVER_ENV") or "{}"))
    with (root / "rex.log").open("w+") as log:
        server = subprocess.Popen(
            [binary, "--autostart=false", "server", "run", "--listen", endpoint,
             "--config", str(config), "--state-dir", str(root / "server"),
             "--block-dir", str(root / "blocks"), "--restore=false", "--tailscale=false",
             "--no-fs", "--log-level=warn"],
            env=server_env, cwd=root, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 5
            while not (root / "rex.sock").is_socket():
                if server.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Disposable Rex server did not start")
                time.sleep(0.05)
            identity = json.loads(request("whoami", "--json").stdout)
            if (identity.get("endpoint"), identity.get("pid"), identity.get("session_count"),
                    identity.get("tailscale", {}).get("state")) != (endpoint, server.pid, 0, "disabled"):
                raise RuntimeError(f"Unexpected Rex fixture identity: {identity}")
            print(f"Isolated Rex {identity['rex_version']} (API {identity['api_revision']})", flush=True)
            process = subprocess.Popen(
                fixture, env=env, stdin=subprocess.DEVNULL, start_new_session=True,
            )
            try:
                status = process.wait(timeout=int(os.environ.get("REX_E2E_TIMEOUT") or 180))
            finally:
                stop(process)
                # Anything the fixture left running (a daemon it started) goes with it.
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            if json.loads(request("session", "ls", "--json").stdout)["sessions"]:
                raise RuntimeError("The E2E fixture left sessions behind")
        except (RuntimeError, subprocess.SubprocessError):
            log.seek(0)
            print(log.read(), file=sys.stderr, end="")
            raise
        finally:
            stop(server)
    require_unreachable()
    shim_result = subprocess.run([str(shim), "whoami"], env=env, capture_output=True)
    if shim_result.returncode != 4:
        raise RuntimeError("The fixture Rex shim did not refuse the stopped server")
    print("Verified empty fixture session list and stopped socket", flush=True)
    return status


if __name__ == "__main__":
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, interrupted)
    rex = os.environ.get("REX_BIN") or shutil.which("rex")
    if rex is None:
        raise SystemExit("Rex is required for the isolated E2E suite")
    cache_base = Path.home() / ".cache" / "rex-atuin" / "t"
    cache_base.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="r-", dir=str(cache_base)) as tmp:
        raise SystemExit(run(Path(tmp), os.path.abspath(rex), sys.argv[1:]))
