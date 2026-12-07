#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_TMP="${TMPDIR:-$HOME/.cache/rex-atuin/tmp}"
mkdir -p "$CACHE_TMP"

echo "=== 1. rex config check ==="
if command -v rex >/dev/null 2>&1; then
  rex config check "$ROOT/tests/config.lua"
else
  echo "rex not on PATH; skipped rex config check"
fi

echo "=== 2. lua helper & fake-atuin unit check ==="
FAKE_BIN="$(mktemp -d "$CACHE_TMP/fake-atuin.XXXXXXXX")"
trap 'rm -rf "$FAKE_BIN"' EXIT

cat > "$FAKE_BIN/atuin" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  search)
    printf '1\t2026-12-07 14:00\t1.2s\tgo test ./...\n'
    printf '0\t2026-12-07 14:01\t0.3s\tgit status -sb\n'
    ;;
  kv)
    case "${2:-}" in
      set) echo "SET:$*" >> "${FAKE_KV_LOG:-/dev/null}" ;;
      get) printf 'harness=codex\ncwd=/tmp/demo\n' ;;
      list)
        if [ "${FAKE_EMPTY_KV:-0}" = "1" ]; then
          printf 'No keys found\n'
        else
          printf 'handoff/demo\n'
        fi
        ;;
    esac
    ;;
  scripts)
    if [ "${FAKE_EMPTY_SCRIPTS:-0}" = "1" ]; then
      printf 'No scripts found\n'
    else
      printf 'fleet-doctor  Run fleet health checks\n'
    fi
    ;;
  threads)
    printf 'thr-123  Fix proxy bearer auth\n'
    ;;
esac
EOF
chmod +x "$FAKE_BIN/atuin"

LUA_BIN=""
for cand in lua lua5.4 luajit; do
  if command -v "$cand" >/dev/null 2>&1; then
    LUA_BIN="$cand"
    break
  fi
done

if [ -n "$LUA_BIN" ]; then
  FAKE_KV_LOG="$FAKE_BIN/kv.log" REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
    package.path = "'"$ROOT"'/lua/?.lua;" .. package.path
    local cfg = require("rex_atuin.config").merge({})
    assert(cfg.split_direction == "horizontal" and cfg.split_side == "after" and cfg.split_ratio == 0.5)
    local a = require("rex_atuin.atuin")
    local hist, err = a.recent_history(cfg, "'"$ROOT"'", {})
    assert(#hist == 2 and hist[1].exit == 1 and hist[1].command == "go test ./...", tostring(err))
    local scripts = a.scripts_list(cfg)
    assert(#scripts == 1 and scripts[1].name == "fleet-doctor")
    local threads = a.threads_list(cfg, 10)
    assert(#threads == 1 and threads[1].id == "thr-123")
    local keys = a.kv_list(cfg)
    assert(#keys == 1 and keys[1] == "handoff/demo")
    local payload = a.build_handoff_payload(cfg, { harness = "codex", cwd = "'"$ROOT"'", history = hist })
    assert(payload:find("harness=codex", 1, true))
    a.kv_set(cfg, "handoff/demo", payload)
  '

  FAKE_EMPTY_SCRIPTS=1 FAKE_EMPTY_KV=1 REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
    package.path = "'"$ROOT"'/lua/?.lua;" .. package.path
    local cfg = require("rex_atuin.config").merge({})
    local a = require("rex_atuin.atuin")
    assert(#a.scripts_list(cfg) == 0, "expected No scripts found to parse as empty")
    assert(#a.kv_list(cfg) == 0, "expected No keys found to parse as empty")
    print("LUA_UNIT_OK")
  '
else
  echo "lua/luajit not on PATH; skipped standalone Lua assertion"
fi
