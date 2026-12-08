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
      set)
        has_key=0
        for arg in "$@"; do
          if [ "$arg" = "--key" ]; then has_key=1; break; fi
        done
        if [ "$has_key" != "1" ]; then
          echo "error: atuin kv set requires --key" >&2
          exit 2
        fi
        echo "SET:$*" >> "${FAKE_KV_LOG:-/dev/null}"
        ;;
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
      printf 'Available scripts:\n'
      printf -- '- fleet-doctor [tags: fleet,gasgrid]\n'
      printf '  Description: Run fleet health checks\n'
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
    assert(#scripts == 1 and scripts[1].name == "fleet-doctor" and scripts[1].description:find("Run fleet health checks", 1, true), "bad scripts_list")
    local threads = a.threads_list(cfg, 10)
    assert(#threads == 1 and threads[1].id == "thr-123")
    local keys = a.kv_list(cfg)
    assert(#keys == 1 and keys[1] == "handoff/demo")
    local payload = a.build_handoff_payload(cfg, { harness = "codex", cwd = "'"$ROOT"'", history = hist })
    assert(payload:find("harness=codex", 1, true))
    a.kv_set(cfg, "handoff/demo", payload)
  '

  # recent_history must supply ATUIN_SESSION when absent (rex.exec path) and leave argv alone when set.
  for session in "" "already-set"; do
    ATUIN_SESSION="$session" SESSION_CASE="$session" "$LUA_BIN" -e '
      package.path = "'"$ROOT"'/lua/?.lua;" .. package.path
      local seen
      _G.rex = { exec = function(argv)
        if argv[1] == "/bin/test" then return { ok = false, code = 1 } end
        seen = argv
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end }
      local cfg = require("rex_atuin.config").merge({})
      require("rex_atuin.atuin").recent_history(cfg, "/tmp", { limit = 1 })
      if os.getenv("SESSION_CASE") == "" then
        assert(seen[1] == "/usr/bin/env" and seen[2]:match("^ATUIN_SESSION=%x+$") and #seen[2] == 46, "expected env ATUIN_SESSION wrapper")
        assert(seen[3] == "atuin" and seen[4] == "search")
      else
        assert(seen[1] == "atuin" and seen[2] == "search", "argv must be untouched when ATUIN_SESSION is set")
      end
    '
  done
  echo "SESSION_WRAP_OK"

  # install.sh: fresh install into a throwaway config dir, keep existing init.lua content, idempotent on re-run.
  INSTALL_CFG="$FAKE_BIN/rexcfg"
  mkdir -p "$INSTALL_CFG"
  printf -- '-- user line\n' > "$INSTALL_CFG/init.lua"
  for _ in 1 2; do
    REX_CONFIG_DIR="$INSTALL_CFG" REPO_URL="$ROOT" REF="$(git -C "$ROOT" rev-parse HEAD)" bash "$ROOT/install.sh" >/dev/null
  done
  [ -f "$INSTALL_CFG/plugins/rex-atuin/lua/rex_atuin/init.lua" ] || { echo "install.sh: plugin not cloned" >&2; exit 1; }
  grep -q '^-- user line$' "$INSTALL_CFG/init.lua" || { echo "install.sh: clobbered init.lua" >&2; exit 1; }
  [ "$(grep -c 'plugins.rex-atuin' "$INSTALL_CFG/init.lua")" = "1" ] || { echo "install.sh: not idempotent" >&2; exit 1; }
  echo "INSTALL_SH_OK"

  FAKE_EMPTY_SCRIPTS=1 FAKE_EMPTY_KV=1 REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
    package.path = "'"$ROOT"'/lua/?.lua;" .. package.path
    local cfg = require("rex_atuin.config").merge({})
    local a = require("rex_atuin.atuin")
    assert(#a.scripts_list(cfg) == 0, "expected No scripts found to parse as empty")
    assert(#a.kv_list(cfg) == 0, "expected No keys found to parse as empty")
  '

  REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
    package.path = "'"$ROOT"'/lua/?.lua;" .. package.path
    local defined_actions = {}
    local last_split, last_kv = nil, nil
    _G.rex = {
      exec = setmetatable({}, {
        __call = function(_, argv)
          if argv[2] == "threads" and argv[3] == "list" then
            return { ok = true, code = 0, stdout = "threads-json", stderr = "" }
          elseif argv[2] == "kv" and argv[3] == "set" then
            last_kv = argv
            return { ok = true, code = 0, stdout = "", stderr = "" }
          elseif argv[2] == "kv" and argv[3] == "get" then
            return { ok = true, code = 0, stdout = "harness=codex\ncwd=/tmp/demo\n", stderr = "" }
          end
          return { ok = true, code = 0, stdout = "", stderr = "" }
        end,
      }),
      json = {
        decode = function()
          return {
            { atuin_id = "thr-json-1", harness = "codex", message_count = 4, cwd = "/tmp/demo", preview = "line one\nline two\nline three" },
          }
        end,
      },
      log = function() end,
      action = function(spec) defined_actions[spec.name] = spec end,
      call = function(method)
        if method == "com.superlogical.terminal.process" then
          return { foreground = { cwd = "/tmp/demo" } }
        end
        return {}
      end,
      layout = { block = function(spec) return spec end },
      session = {
        new_split = function(spec) last_split = spec; return { block_ids = { "blk-new" } } end,
        new_window = function(spec) last_split = spec; return { block_ids = { "blk-win" } } end,
      },
      ui = { pick = function() return nil, "cancelled" end },
    }

    local cfg = require("rex_atuin.config").merge({})
    local a = require("rex_atuin.atuin")
    local threads = a.threads_list(cfg, 3)
    assert(#threads == 1 and threads[1].id == "thr-json-1", "expected JSON thread")
    assert(threads[1].summary == "line one line two line three", "expected collapsed single-line preview")

    require("rex_atuin.actions").define(cfg)
    local ctx = { session_id = "ses-1", block_id = "blk-1" }

    local sw = defined_actions.atuin_switch_harness.run(ctx, { harness = "codex", note = "hi" })
    assert(sw.harness == "codex" and sw.handoff_key == "handoff/demo")
    assert(last_kv[4] == "--namespace" and last_kv[6] == "--key" and last_kv[7] == "handoff/demo")
    assert(last_split.layout.options.env.REX_ATUIN_HANDOFF_KEY == "handoff/demo")
    assert(last_split.layout.options.env.REX_ATUIN_FROM_BLOCK == "blk-1")
    assert(last_split.layout.options.command[1] == "codex")

    local saved = defined_actions.atuin_handoff.run(ctx, { save = true, key = "test/smoke", note = "smoke" })
    assert(saved.saved == "test/smoke")
    local resumed = defined_actions.atuin_handoff.run(ctx, { key = "test/smoke" })
    assert(resumed.resumed == "test/smoke")
    assert(last_split.layout.options.env.REX_ATUIN_HANDOFF_KEY == "test/smoke")

    local rb = defined_actions.atuin_runbooks.run(ctx, { name = "fleet-doctor" })
    assert(rb.script == "fleet-doctor")
    assert(last_split.layout.options.exit and last_split.layout.options.exit.on_completion == false)

    print("LUA_UNIT_OK")
  '

  HOME="$FAKE_BIN/home" REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
    package.path = "'"$ROOT"'/lua/?.lua;" .. package.path
    local defined, last_split, last_set = {}, nil, nil
    local profiles = {
      default = { chain = { { harness = "agy", model = "claude-sonnet-5-5-medium" }, { harness = "codex", model = "default" } } },
      monitors = { chain = { { harness = "agy", model = "claude-sonnet-5-5-low" }, { harness = "codex", model = "default" } } },
    }
    local exhausted = {}
    local active = "default"
    local function future() return (os.time() + 3600) * 1000 end
    _G.rex = {
      exec = setmetatable({}, { __call = function(_, argv)
        local out = ""
        if argv[2] == "kv" and argv[3] == "get" then
          local ns, key = argv[5], argv[6]
          assert(ns == "agent-run" or argv[7] == nil, "unexpected kv get")
          if key == "profiles" then out = "PROFILES" elseif key == "active" then out = active end
        elseif argv[2] == "kv" and argv[3] == "set" then
          last_set = argv
        elseif argv[1] == "/bin/cat" and argv[2]:find("exhausted.json", 1, true) then
          out = "EX"
        end
        return { ok = true, code = 0, stdout = out, stderr = "" }
      end }),
      json = { decode = function(t) if t == "PROFILES" then return profiles elseif t == "EX" then return exhausted end end },
      log = function() end,
      action = function(spec) defined[spec.name] = spec end,
      call = function() return { foreground = { cwd = "/tmp/demo" } } end,
      layout = { block = function(spec) return spec end },
      session = { new_split = function(spec) last_split = spec; return { block_ids = { "blk-new" } } end },
      ui = { pick = function(o) return "monitors" end },
    }
    local cfg = require("rex_atuin.config").merge({})
    require("rex_atuin.actions").define(cfg)
    local ctx = { session_id = "s", block_id = "b" }

    -- no explicit harness: first entry of active profile, with model flag
    local r = defined.atuin_switch_harness.run(ctx, {})
    assert(r.harness == "agy" and r.profile == "default" and r.model == "claude-sonnet-5-5-medium", "profile head")
    local cmd = last_split.layout.options.command
    assert(cmd[1] == "agy" and cmd[2] == "--model" and cmd[3] == "claude-sonnet-5-5-medium", "agy model flag")

    -- agy exhausted -> codex (default model adds no flag)
    exhausted["agy/*"] = { ["until"] = future() }
    r = defined.atuin_switch_harness.run(ctx, {})
    assert(r.harness == "codex" and #last_split.layout.options.command == 1, "skip exhausted harness")

    -- expired marks are ignored
    exhausted["agy/*"] = { ["until"] = 1000 }
    r = defined.atuin_switch_harness.run(ctx, {})
    assert(r.harness == "agy", "expired mark ignored")

    -- explicit harness still wins
    r = defined.atuin_switch_harness.run(ctx, { harness = "opencode" })
    assert(r.harness == "opencode" and r.profile == nil)

    -- profile picker writes active and reports chain
    local sp = defined.atuin_switch_profile.run(ctx, {})
    assert(sp.profile == "monitors" and #sp.chain == 2 and sp.chain[1] == "agy/claude-sonnet-5-5-low", "switch profile")
    assert(last_set[4] == "--namespace" and last_set[5] == "agent-run" and last_set[7] == "active" and last_set[8] == "monitors", "active written")
    sp = defined.atuin_switch_profile.run(ctx, { profile = "default" })
    assert(sp.profile == "default" and last_set[8] == "default")
    print(defined.atuin_switch_profile.run(ctx, { profile = "nope" }).message)

    print("AGENT_RUN_UNIT_OK")
  '
else
  echo "lua/luajit not on PATH; skipped standalone Lua assertion"
fi
