"""Opt-in live Atuin sync drill. Writes a unique harmless history entry and temporary KV."""
from pathlib import Path
import inspect
import json
import secrets
import subprocess
import sys


def worker(files, token, source_session=None, isolated=False):
    import shlex
    receive = source_session is not None
    import json
    import os
    from pathlib import Path
    import shutil
    import subprocess
    import tempfile
    import time

    home = Path.home()
    cache = home / ".cache"
    cache.mkdir(exist_ok=True)
    rex = shutil.which("rex") or "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
    atuin = shutil.which("atuin")
    if not atuin or not os.access(rex, os.X_OK):
        raise SystemExit("Rex and Atuin must be installed on both machines")
    key = "handoff/" + token
    marker = "echo " + token
    project = cache / token
    thread = token[-32:]
    note = "continue-" + token
    messages = ["Investigate " + token, "Checkpoint " + token]
    with tempfile.TemporaryDirectory(dir=cache, prefix="rx-") as scratch:
        base = Path(scratch)
        endpoint = "unix://" + scratch + "/r.sock"
        env = dict(HOME=str(home), SHELL="/bin/sh", TMPDIR=scratch, REX_SERVER=endpoint,
                   PATH=str(Path(atuin).parent) + ":/usr/bin:/bin", ATUIN_SESSION=token[-32:])
        env["CODEX_HOME"] = str(base / "codex-home")
        env["USER"] = os.environ.get("USER", home.name)
        if "XDG_RUNTIME_DIR" in os.environ:
            env["XDG_RUNTIME_DIR"] = os.environ["XDG_RUNTIME_DIR"]
        if isolated:
            # Rex panes may have a different XDG config tree. Every process
            # using the fixture account must use the same loopback service.
            for name in ("ATUIN_CONFIG_DIR", "ATUIN_DATA_DIR", "ATUIN_SYNC_ADDRESS"):
                env[name] = os.environ[name]
            assert env["ATUIN_SYNC_ADDRESS"].startswith("http://127.0.0.1:")
        env["TOKIO_WORKER_THREADS"] = "2"
        # Atuin writes the real converted transcript. Stop at the Codex CLI
        # boundary, before an interactive model or a real account can be used.
        Path(env["CODEX_HOME"]).mkdir()
        tools = base / "bin"
        tools.mkdir()
        codex = tools / "codex"
        codex.write_text('#!/bin/sh\n[ "$1" = resume ] || exit 3\nprintf "%s" "$2" > "$CODEX_HOME/received"\nexec sleep 60\n')
        codex.chmod(0o700)
        # Atuin discovers persistent launchd executables by scanning PATH.
        # Keep the disposable wrapper outside that search path.
        bridge = base / "atuin-test-bridge"
        client = shlex.quote(atuin)
        bridge.write_text("#!/bin/sh\nexport CODEX_HOME=" + shlex.quote(env["CODEX_HOME"]) +
                          "\nexport PATH=" + shlex.quote(str(tools)) + ":/usr/bin:/bin\n" +
                          'if [ "$1 $2" = "threads resume" ]; then\n' +
                          '  ' + client + ' "$@"\n  rc=$?\n' +
                          '  echo "$rc" > "$CODEX_HOME/resume-exit"\n  exit "$rc"\nfi\n' +
                          'exec ' + client + ' "$@"\n')
        bridge.chmod(0o700)
        for name, content in files.items():
            path = base / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)
        config = base / "config.lua"
        config.write_text('dofile(' + json.dumps(str(base / "init.lua")) +
                          ').setup{kv_handoff=true,kv_namespace="rex-sync-test",history_limit=1,atuin_bin=' + json.dumps(str(bridge)) + '}')
        cli = [rex, "--server", endpoint, "--autostart=false", "--timeout=20s"]

        def run(*args):
            # Never log history, the KV payload or account diagnostics.
            out = subprocess.run(args, cwd=project, env=env, capture_output=True, timeout=600 if args[1] in ("search", "sync") else 60)
            if out.returncode:
                raise SystemExit("Failed: " + Path(args[0]).name + " " +
                                 (args[4] if args[0] == rex else args[1]))
            return out.stdout.decode().strip()

        project.mkdir(mode=0o700)
        try:
            with subprocess.Popen([rex, "server", "run", "--listen", endpoint,
                                   "--config", str(config), "--state-dir", scratch + "/state",
                                   "--block-dir", scratch + "/blocks", "--restore=false",
                                   "--tailscale=false"], env=env, cwd=base, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as server:
                try:
                    for _ in range(200):
                        if (base / "r.sock").is_socket():
                            break
                        time.sleep(.05)
                    identity = json.loads(run(*cli, "whoami", "--json"))
                    assert (identity["pid"], identity["endpoint"], identity["session_count"]) == (server.pid, endpoint, 0)
                    assert identity["tailscale"]["state"] == "disabled"
                    seed = base / "seed"
                    seed.write_text("""#!/bin/sh
set -eu
export ATUIN_SESSION="$THREAD"
export PATH="$(dirname "$ATUIN"):/usr/bin:/bin"
exec 2>"$READY.error"
trap 'echo failed > "$READY.failed"' EXIT
echo start > "$READY.step"
id=$(atuin history start -- "$MARKER")
echo end > "$READY.step"
atuin history end --exit 0 --duration 1000000 "$id"
echo thread > "$READY.step"
atuin threads push --harness antigravity --session "$THREAD" < "$MESSAGES"
touch "$READY"
exec sleep 900
""")
                    seed.chmod(0o700)
                    data = base / "messages"
                    data.write_text("".join(json.dumps({"v": 1, "id": str(i), "role": role,
                        "content": [{"type": "text", "text": messages[i]}]}) + "\n"
                        for i, role in enumerate(("user", "assistant"))))
                    overrides = [k + "=" + env[k] for k in (
                        "ATUIN_SYNC_ADDRESS", "ATUIN_CONFIG_DIR", "ATUIN_DATA_DIR", "XDG_RUNTIME_DIR"
                    ) if k in env]
                    origin = json.loads(run(*cli, "session", "new", token, "-c", str(project if not receive else base),
                                            "--shell=none", "--json", "--", *(
                                            ["sleep", "900"] if receive else ["/usr/bin/env", *overrides, "MARKER=" + marker,
                                             "ATUIN=" + atuin, "MESSAGES=" + str(data), "THREAD=" + thread, "READY=" + str(base / "ready"),
                                             str(seed)])))
                    sid = origin["session_id"]
                    bid = origin["initial_windows"][0]["block_ids"][0]
                    action = [*cli, "do", "atuin_handoff", "-s", sid, "-b", bid, "--json", "key=" + key]
                    if not receive:
                        for _ in range(600):
                            if (base / "ready.failed").exists():
                                if isolated:
                                    print((base / "ready.error").read_text()[:500], flush=True)
                                raise SystemExit("Source failed at " + (base / "ready.step").read_text())
                            if (base / "ready").exists():
                                break
                            time.sleep(.1)
                        else:
                            step = base / "ready.step"
                            raise SystemExit("Source pane failed at " + (step.read_text() if step.exists() else "launch"))
                        assert json.loads(run(*action, "save=true", "note=" + note))["saved"] == key
                    print("Syncing", "destination" if receive else "source", flush=True)
                    run(atuin, "sync")
                    payload = run(atuin, "kv", "get", "-n", "rex-sync-test", key)
                    assert "session=" + (source_session or sid) in payload.splitlines()
                    assert "note=" + note in payload.splitlines()
                    assert marker in payload.split("## Recent Commands")[-1]
                    source_dir = next(line[4:] for line in payload.splitlines() if line.startswith("cwd="))
                    assert marker in run(atuin, "search", "--cmd-only", "--filter-mode", "global",
                                         "--cwd", source_dir, "--limit", "2").splitlines()
                    if receive:
                        dest = json.loads(run(*action, "target=split"))
                        assert dest["resumed"] == key and dest["block_id"] != bid
                        for _ in range(50):
                            proc = json.loads(run(*cli, "api", "call", "-s", sid,
                                "com.superlogical.terminal.process", json.dumps({"block_id": dest["block_id"]})))
                            if any(p and p.get("cwd") == str(project) for p in (proc, proc.get("foreground"), proc.get("child"))):
                                break
                            time.sleep(.1)
                        else:
                            raise SystemExit("Resumed pane did not enter the corresponding local directory")
                        assert sid != source_session
                        # Verify the receiving shell itself can read the original
                        # note and history through the key set by atuin_handoff.
                        proof = base / "received-context"
                        command = (shlex.quote(atuin) + ' kv get -n rex-sync-test "$REX_ATUIN_HANDOFF_KEY" > '
                                   + shlex.quote(str(proof)))
                        run(*cli, "send", "-s", sid, "-b", dest["block_id"], command)
                        run(*cli, "send-key", "-s", sid, "-b", dest["block_id"], "enter")
                        for _ in range(300):
                            if proof.exists() and proof.read_text().strip() == payload:
                                break
                            time.sleep(.1)
                        else:
                            raise SystemExit("Destination pane did not receive the original context")
                        # The second action originates inside the resumed project pane.
                        result = json.loads(run(*cli, "do", "atuin_threads", "-s", sid, "-b", dest["block_id"],
                                                "id=" + thread, "harness=codex", "--json"))
                        assert result["thread_id"] == thread
                        codex_home = Path(env["CODEX_HOME"])
                        receipt = codex_home / "received"
                        # Real accounts may need to decrypt a large thread store.
                        # Keep the small CI fixture strict. Never log pane contents.
                        started = time.monotonic()
                        exited = codex_home / "resume-exit"
                        while time.monotonic() - started < (30 if isolated else 300):
                            if receipt.exists() and receipt.stat().st_size:
                                break
                            if exited.exists() and exited.stat().st_size:
                                code = int(exited.read_text())
                                raise SystemExit(f"Atuin resume exited {code} before Codex handoff")
                            time.sleep(.1)
                        else:
                            raise SystemExit("Timed out waiting for Codex resume receipt")
                        print(f"Codex receipt after {time.monotonic() - started:.1f}s", flush=True)
                        transcripts = list(codex_home.glob("sessions/**/*" + receipt.read_text() + ".jsonl"))
                        assert len(transcripts) == 1
                        text = transcripts[0].read_text()
                        assert all(m in text for m in messages)
                        print("PASS distinct Rex sessions, source note, shell history, Antigravity turns in Codex rollout")
                        run(atuin, "kv", "delete", "-n", "rex-sync-test", key)
                        run(atuin, "sync")
                    run(*cli, "session", "kill", sid)
                    assert not json.loads(run(*cli, "session", "ls", "--json"))["sessions"]
                finally:
                    server.terminate()
                    try:
                        server.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        server.kill()
        finally:
            project.rmdir()
    print("PASS", "synced history and resumed in destination checkout" if receive else "saved source handoff and history")


    return sid


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1].startswith("-") or not __debug__:
        raise SystemExit("Usage: python3 -I tests/two-box.py SSH_HOST")
    root = Path(__file__).resolve().parents[1]
    files = {str(f.relative_to(root)): f.read_text() for f in [root / "init.lua", *(root / "lua").rglob("*.lua")]}
    token = "rex-sync-" + secrets.token_hex(16)
    sid = worker(files, token)
    source = inspect.getsource(worker) + "\nworker(" + repr(files) + ", " + repr(token) + ", " + repr(sid) + ")\n"
    subprocess.run(["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", sys.argv[1],
                    "/usr/bin/python3 -I -"], input=source, text=True, check=True, timeout=2100)
