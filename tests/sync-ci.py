"""Real Atuin sync between two independent Rex homes, without production credentials."""
import os
from pathlib import Path
import runpy
import secrets
import signal
import socket
import subprocess
import tempfile
import time
from contextlib import contextmanager


@contextmanager
def service(argv, env):
    proc = subprocess.Popen(argv, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        yield proc
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def test(root):
    worker = runpy.run_path("tests/two-box.py")["worker"]
    files = {str(f): f.read_text() for f in [Path("init.lua"), *Path("lua").rglob("*.lua")]}
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    db = root / "server.db"
    db.touch()
    endpoint = f"http://127.0.0.1:{port}"
    env = dict(PATH=os.environ["PATH"], HOME=str(root), TMPDIR=str(root), TOKIO_WORKER_THREADS="2")
    server_env = dict(env, ATUIN_DB_URI="sqlite://" + str(db), ATUIN_OPEN_REGISTRATION="true",
                      ATUIN_HOST="127.0.0.1", ATUIN_PORT=str(port))
    with service(["atuin-server", "start"], server_env) as server:
        for _ in range(100):
            if server.poll() is not None:
                raise SystemExit("Atuin server startup failed")
            try:
                socket.create_connection(("127.0.0.1", port), timeout=1).close()
                break
            except OSError:
                time.sleep(.1)
        else:
            raise SystemExit("Atuin sync server not ready")
        password = secrets.token_hex(32)
        token = "rex-sync-" + secrets.token_hex(16)
        sid = None
        for machine in ("source", "destination"):
            home = root / machine
            conf = home / ".config/atuin"
            conf.mkdir(parents=True)
            (conf / "config.toml").write_text(f'sync_address = "{endpoint}"\nauto_sync = false\n'
                'local_timeout = 60\n[threads]\nenabled = true\n[daemon]\nenabled = true\n')
            os.environ.clear()
            runtime = home / "run"
            runtime.mkdir(mode=0o700)
            os.environ.update(env, HOME=str(home), XDG_RUNTIME_DIR=str(runtime),
                              ATUIN_CONFIG_DIR=str(conf), ATUIN_SYNC_ADDRESS=endpoint,
                              ATUIN_DATA_DIR=str(home / ".local/share/atuin"))
            def auth(*args, **extra):
                result = subprocess.run(["atuin", *args], env=dict(os.environ, **extra),
                    capture_output=True, stdin=subprocess.DEVNULL, timeout=60)
                if result.returncode:
                    raise SystemExit("Fixture failed at " + args[0])
                return result.stdout.decode().strip()
            if not sid:
                auth("register", "-u", "fixture", "-e", "fixture@example.org", ATUIN_PASSWORD=password)
                key = auth("key")
            else:
                auth("login", "-u", "fixture", ATUIN_PASSWORD=password, ATUIN_ENCRYPTION_KEY=key)
            with service(["atuin", "daemon", "start"], os.environ.copy()) as daemon:
                for _ in range(100):
                    if daemon.poll() is not None:
                        raise SystemExit("Atuin daemon startup failed")
                    if b"Daemon running" in subprocess.run(["atuin", "daemon", "status"], capture_output=True).stdout:
                        break
                    time.sleep(.1)
                else:
                    raise SystemExit("Daemon was not ready")
                sid = worker(files, token, sid, isolated=True)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    # Without these a cancelled run skips every finally: the servers and scratch stay.
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, interrupted)
    base = os.environ.get("TMPDIR") or str(Path.home() / ".cache" / "rex-e2e")
    if base == "/tmp" or base.startswith("/tmp/"):
        base = str(Path.home() / ".cache" / "rex-e2e")
    Path(base).mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=base, prefix="at-") as scratch:
        test(Path(scratch))
