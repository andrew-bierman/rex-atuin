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

echo "=== settings lock: one holder at a time ==="
LOCK_TMP="$(mktemp -d "$CACHE_TMP/lock.XXXXXXXX")"
trap 'rm -rf "$LOCK_TMP"' EXIT
sed -n '/^local LOCK_SCRIPT = \[=\[$/,/^\]=\]$/p' "$ROOT/lua/rex_atuin/actions.lua" | sed '1d;$d' > "$LOCK_TMP/lock.sh"
[ -s "$LOCK_TMP/lock.sh" ] || { echo "LOCK_SCRIPT not found in actions.lua" >&2; exit 1; }
lock="$LOCK_TMP/state/settings.lock"
mkdir -p "$lock"; date +%s > "$lock/at"
sh "$LOCK_TMP/lock.sh" "$lock" 40 & waiter=$!
sleep 0.6
# The lock changes hands: its next holder has made the folder and not yet written the time.
rm -rf "$lock"; mkdir "$lock"
sleep 0.5
[ ! -e "$lock/at" ] || { echo "a waiter took a lock that was just made" >&2; exit 1; }
rm -rf "$lock"
wait "$waiter" || { echo "a waiter did not get a free lock" >&2; exit 1; }
# A holder cut off before it wrote the time does not block later changes for good.
rm -rf "$lock"; mkdir "$lock"
sh "$LOCK_TMP/lock.sh" "$lock" 40 || { echo "an abandoned lock without a time was never taken over" >&2; exit 1; }
# Several waiters find a stale lock at the same moment: one of them gets it, not all.
for round in 1 2 3 4 5; do
  mkdir -p "$LOCK_TMP/race$round/settings.lock"
  echo 1000 > "$LOCK_TMP/race$round/settings.lock/at"
done
racers=()
for round in 1 2 3 4 5; do
  for _ in 1 2 3 4; do
    sh "$LOCK_TMP/lock.sh" "$LOCK_TMP/race$round/settings.lock" 40 2>/dev/null & racers+=("$!")
  done
done
# One winner per lock exits at once; give a loaded machine time to get there, not a fixed 3 seconds.
for _ in $(seq 1 200); do
  exited=0
  for racer in "${racers[@]}"; do case "$(ps -o stat= -p "$racer" 2>/dev/null)" in ''|Z*) exited=$(( exited + 1 )) ;; esac; done
  [ "$exited" -ge 5 ] && break
  sleep 0.1
done
won=0
for racer in "${racers[@]}"; do
  # Still waiting is what a loser does; it is stopped here, not waited out.
  if kill "$racer" 2>/dev/null; then wait "$racer" 2>/dev/null || true
  elif wait "$racer"; then won=$(( won + 1 )); fi
done
[ "$won" = 5 ] || { echo "5 stale locks were taken over by $won waiters, expected one each" >&2; exit 1; }
rm -rf "$LOCK_TMP"
echo "SETTINGS_LOCK_OK"

echo "=== 2. lua helper & fake-atuin unit check ==="
FAKE_BIN="$(mktemp -d "$CACHE_TMP/fake-atuin.XXXXXXXX")"
trap 'rm -rf "$FAKE_BIN"' EXIT

cat > "$FAKE_BIN/atuin" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  search)
    printf '1\t2026-12-07 14:00\t1.2s\tgo test ./...\0'
    printf '0\t2026-12-07 14:01\t0.3s\tgit status -sb\0'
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
          : # real atuin prints nothing for an empty namespace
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
        require("rex_atuin.atuin").recent_history(cfg, "/tmp", { global = true, query = "foo bar", limit = 5 })
        local has_cwd, has_sep, has_foo, has_bar = false, false, false, false
        for _, v in ipairs(seen) do
          if v == "--cwd" then has_cwd = true end
          if v == "--" then has_sep = true end
          if v == "foo" then has_foo = true end
          if v == "bar" then has_bar = true end
        end
        assert(not has_cwd and has_sep and has_foo and has_bar, "expected global query without --cwd")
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
  # An install cut off mid-clone leaves a folder that is not a checkout: the next
  # run must recover, keep the leftovers aside, and not add a second setup block.
  for leftover in empty-git no-git; do
    rm -rf "$INSTALL_CFG/plugins"
    mkdir -p "$INSTALL_CFG/plugins/rex-atuin"
    if [ "$leftover" = empty-git ]; then
      mkdir "$INSTALL_CFG/plugins/rex-atuin/.git"
    else
      printf 'half a file\n' > "$INSTALL_CFG/plugins/rex-atuin/init.lua"
    fi
    REX_CONFIG_DIR="$INSTALL_CFG" REPO_URL="$ROOT" REF="$(git -C "$ROOT" rev-parse HEAD)" bash "$ROOT/install.sh" >/dev/null 2>&1 ||
      { echo "install.sh: did not recover from a partial plugin folder ($leftover)" >&2; exit 1; }
    [ -f "$INSTALL_CFG/plugins/rex-atuin/lua/rex_atuin/init.lua" ] || { echo "install.sh: no checkout after recovery ($leftover)" >&2; exit 1; }
    ls -d "$INSTALL_CFG/plugins/rex-atuin.broken."* >/dev/null 2>&1 || { echo "install.sh: leftovers were not kept aside ($leftover)" >&2; exit 1; }
    [ "$(grep -c 'plugins.rex-atuin' "$INSTALL_CFG/init.lua")" = "1" ] || { echo "install.sh: setup block duplicated after recovery" >&2; exit 1; }
  done
  # A config that loads the plugin with dofile() already has it: add nothing.
  printf 'dofile(os.getenv("HOME") .. "/Code/rex-atuin/init.lua").setup{}\n' > "$INSTALL_CFG/init.lua"
  REX_CONFIG_DIR="$INSTALL_CFG" REPO_URL="$ROOT" REF="$(git -C "$ROOT" rev-parse HEAD)" bash "$ROOT/install.sh" >/dev/null
  if grep -q 'plugins\.rex-atuin' "$INSTALL_CFG/init.lua"; then echo "install.sh: added a second setup beside dofile()" >&2; exit 1; fi
  # A "-" earlier on the line (a hyphen in the home folder), and the README's Amber
  # spec, both already load the plugin.
  for existing in 'dofile("/home/first-last/Code/rex-atuin/init.lua").setup({})' '{ "andrew-bierman/rex-atuin", version = "^0.3.0", main = "rex_atuin" },'; do
    printf '%s\n' "$existing" > "$INSTALL_CFG/init.lua"
    REX_CONFIG_DIR="$INSTALL_CFG" REPO_URL="$ROOT" REF="$(git -C "$ROOT" rev-parse HEAD)" bash "$ROOT/install.sh" >/dev/null
    if grep -q 'plugins\.rex-atuin' "$INSTALL_CFG/init.lua"; then echo "install.sh: added a second setup beside: $existing" >&2; exit 1; fi
  done
  # A mention inside a comment loads nothing: the block is still added.
  for commented in '-- require("plugins.rex-atuin").setup({})' "$(printf -- '--[[\nrequire("plugins.rex-atuin").setup({})\n]]')"; do
    printf '%s\n' "$commented" > "$INSTALL_CFG/init.lua"
    REX_CONFIG_DIR="$INSTALL_CFG" REPO_URL="$ROOT" REF="$(git -C "$ROOT" rev-parse HEAD)" bash "$ROOT/install.sh" > "$FAKE_BIN/install.out"
    grep -q 'added the rex-atuin setup block' "$FAKE_BIN/install.out" && [ "$(tail -n 3 "$INSTALL_CFG/init.lua" | head -n 1)" = 'require("plugins.rex-atuin").setup({' ] ||
      { echo "install.sh: a commented-out mention counted as installed: $commented" >&2; exit 1; }
  done
  # An argument is refused, not ignored (REF= picks the version); nothing is installed.
  rm -rf "$INSTALL_CFG/plugins"
  for bad_arg in v0.1.0 --ref; do
    rc=0
    REX_CONFIG_DIR="$INSTALL_CFG" REPO_URL="$ROOT" bash "$ROOT/install.sh" "$bad_arg" >/dev/null 2>"$FAKE_BIN/install.err" || rc=$?
    [ "$rc" = 2 ] && grep -q "unknown argument: $bad_arg" "$FAKE_BIN/install.err" && [ ! -e "$INSTALL_CFG/plugins" ] ||
      { echo "install.sh: argument $bad_arg was not refused (rc=$rc)" >&2; exit 1; }
  done
  REX_CONFIG_DIR="$INSTALL_CFG" bash "$ROOT/install.sh" --help | grep -q 'REF=' || { echo "install.sh: --help prints no usage" >&2; exit 1; }
  [ ! -e "$INSTALL_CFG/plugins" ] || { echo "install.sh: --help installed something" >&2; exit 1; }
  # A version that does not exist says so, and leaves init.lua alone.
  printf -- '-- user line\n' > "$INSTALL_CFG/init.lua"
  rc=0
  REX_CONFIG_DIR="$INSTALL_CFG" REPO_URL="$ROOT" REF=v99.99.99 bash "$ROOT/install.sh" >/dev/null 2>"$FAKE_BIN/install.err" || rc=$?
  [ "$rc" = 1 ] && grep -q 'no tag, branch or commit named v99.99.99' "$FAKE_BIN/install.err" ||
    { echo "install.sh: a missing version was not reported (rc=$rc): $(cat "$FAKE_BIN/install.err")" >&2; exit 1; }
  [ "$(cat "$INSTALL_CFG/init.lua")" = "-- user line" ] || { echo "install.sh: a failed install changed init.lua" >&2; exit 1; }
  # Without REX_CONFIG_DIR the config folder follows XDG_CONFIG_HOME, as Rex's does,
  # and a failed config check shows Rex's own diagnostics.
  XDG_HOME="$FAKE_BIN/xdg-home"
  mkdir -p "$XDG_HOME/cfg/rex" "$XDG_HOME/bin"
  printf '#!/bin/sh\necho "init.lua:3: fake diagnostic from rex"\nexit 1\n' > "$XDG_HOME/bin/rex"
  chmod +x "$XDG_HOME/bin/rex"
  rc=0
  env -u REX_CONFIG_DIR HOME="$XDG_HOME" XDG_CONFIG_HOME="$XDG_HOME/cfg" PATH="$XDG_HOME/bin:$PATH" REPO_URL="$ROOT" REF="$(git -C "$ROOT" rev-parse HEAD)" \
    bash "$ROOT/install.sh" >/dev/null 2>"$FAKE_BIN/install.err" || rc=$?
  [ -f "$XDG_HOME/cfg/rex/plugins/rex-atuin/init.lua" ] || { echo "install.sh: did not install under XDG_CONFIG_HOME" >&2; exit 1; }
  [ "$rc" = 1 ] && grep -q 'fake diagnostic from rex' "$FAKE_BIN/install.err" ||
    { echo "install.sh: a failed rex config check hid its diagnostics (rc=$rc): $(cat "$FAKE_BIN/install.err")" >&2; exit 1; }
  echo "INSTALL_SH_OK"

  FAKE_EMPTY_SCRIPTS=1 FAKE_EMPTY_KV=1 REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
    package.path = "'"$ROOT"'/lua/?.lua;" .. package.path
    local cfg = require("rex_atuin.config").merge({})
    local a = require("rex_atuin.atuin")
    assert(#a.scripts_list(cfg) == 0, "expected No scripts found to parse as empty")
    assert(#a.kv_list(cfg) == 0, "expected an empty namespace to list no keys")
  '

  mkdir -p "$FAKE_BIN/codex"
  cat > "$FAKE_BIN/codex/session_index.jsonl" <<'EOF'
{"id":"01a275c7-b4b0-70d1-ac6d-f4e7396979ec","thread_name":"Explore simple macOS tiling","updated_at":"2026-12-14T18:20:50Z"}
EOF
  CODEX_HOME="$FAKE_BIN/codex" REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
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

    local cfg = require("rex_atuin.config").merge({ kv_handoff = true })
    local a = require("rex_atuin.atuin")
    local threads = a.threads_list(cfg, 3)
    assert(#threads == 1 and threads[1].id == "thr-json-1", "expected JSON thread")
    assert(threads[1].summary == "line one line two line three", "expected collapsed single-line preview")

    require("rex_atuin.actions").define(cfg)
    local ctx = { session_id = "ses-1", block_id = "blk-1" }

    local function expected_shell_path()
      local s = os.getenv("SHELL")
      if s and s ~= "" then
        local f = io.open(s, "r")
        if f then f:close(); return s end
      end
      for _, c in ipairs({ "/bin/bash", "/usr/bin/bash", "/bin/zsh", "/usr/bin/zsh", "/bin/sh" }) do
        local f = io.open(c, "r")
        if f then f:close(); return c end
      end
      return "/bin/sh"
    end
    local expected_shell = expected_shell_path()

    local sw = defined_actions.atuin_switch_harness.run(ctx, { harness = "codex", note = "hi" })
    assert(sw.harness == "codex" and sw.handoff_key == "handoff/demo")
    assert(last_kv[4] == "--namespace" and last_kv[6] == "--key" and last_kv[7] == "handoff/demo")
    assert(last_split.layout.options.env.REX_ATUIN_HANDOFF_KEY == "handoff/demo")
    assert(last_split.layout.options.env.REX_ATUIN_FROM_BLOCK == "blk-1")
    assert(last_split.layout.options.command[1] == expected_shell)
    assert(last_split.layout.options.command[2] == "-lc")
    assert(last_split.layout.options.command[3] == "exec '\''codex'\''")

    local sw_win = defined_actions.atuin_switch_harness.run(ctx, { harness = "codex", target = "new_window" })
    assert(sw_win.mode == "new_window")
    assert(last_split.layout.options.command[1] == expected_shell)
    assert(last_split.layout.options.command[2] == "-lc")
    assert(last_split.layout.options.command[3] == "exec '\''codex'\''")

    -- target=new_window without ctx.session_id fails with actionable -s / REX_SESSION guidance
    local ok_no_ses, err_no_ses = pcall(defined_actions.atuin_switch_harness.run, {}, { harness = "codex", target = "new_window" })
    assert(not ok_no_ses and tostring(err_no_ses):find("pass -s <session> or set REX_SESSION", 1, true), "expected clear -s / REX_SESSION error when ctx.session_id is absent")

    local saved = defined_actions.atuin_handoff.run(ctx, { save = true, key = "test/smoke", note = "smoke" })
    assert(saved.saved == "test/smoke")
    local resumed = defined_actions.atuin_handoff.run(ctx, { key = "test/smoke" })
    assert(resumed.resumed == "test/smoke")
    assert(last_split.layout.options.env.REX_ATUIN_HANDOFF_KEY == "test/smoke")

    local rb = defined_actions.atuin_runbooks.run(ctx, { name = "fleet-doctor" })
    assert(rb.script == "fleet-doctor")
    assert(last_split.layout.options.exit and last_split.layout.options.exit.on_completion == false)

    -- normalize_thread_harness aliases and validation
    assert(a.normalize_thread_harness("agy") == "antigravity")
    assert(a.normalize_thread_harness("claude") == "claude-code")
    assert(a.normalize_thread_harness("  Codex ") == "codex")
    assert(a.normalize_thread_harness("bad harness") == nil)

    -- threads_search decodes { session = { ... } } JSON and atuin_threads supports query + harness alias
    local prev_exec, prev_decode, prev_pick = _G.rex.exec, _G.rex.json.decode, _G.rex.ui.pick
    _G.rex.exec = setmetatable({}, {
      __call = function(_, argv)
        if argv[2] == "threads" and argv[3] == "search" then
          return { ok = true, code = 0, stdout = "search-json", stderr = "" }
        end
        return prev_exec(argv)
      end,
    })
    _G.rex.json.decode = function(s)
      if s == "search-json" then
        return {
          { session = { atuin_id = "thr-search-1", harness = "codex", message_count = 12, cwd = "/tmp/tiles", preview = "tiling preview" } },
        }
      end
      return prev_decode(s)
    end
    local searched = a.threads_search(cfg, "macos tiling", { limit = 5 })
    assert(#searched == 2 and searched[1].id == "01a275c7-b4b0-70d1-ac6d-f4e7396979ec" and searched[2].id == "thr-search-1", "expected codex title + search JSON decode")
    -- Codex session_index.jsonl title matching + list enrichment
    local codex_hits = a.threads_search(cfg, "explore simple macos tiling", { limit = 5 })
    assert(codex_hits[1] and codex_hits[1].id == "01a275c7-b4b0-70d1-ac6d-f4e7396979ec", "expected codex session_index hit first")
    assert(codex_hits[1].summary == "Explore simple macOS tiling" and codex_hits[1].harness == "codex")
    _G.rex.json.decode = function(s)
      if s == "threads-json" then
        return {
          { atuin_id = "01a275c9", session_id = "01a275c7-b4b0-70d1-ac6d-f4e7396979ec", harness = "codex", message_count = 1350, cwd = "/tmp", preview = "raw prompt" },
        }
      end
      return prev_decode(s)
    end
    local enriched = a.threads_list(cfg, 5)
    assert(#enriched == 1 and enriched[1].summary == "Explore simple macOS tiling", "expected threads_list to enrich codex title")

    -- Regression: output rex.json cannot decode (a warning ahead of the JSON) is an error, not a raised
    -- Lua error and not threads invented from the text.
    _G.rex.exec = setmetatable({}, {
      __call = function(_, argv)
        if argv[2] == "threads" then return { ok = true, code = 0, stdout = "warning: stale\n[{oops", stderr = "" } end
        return prev_exec(argv)
      end,
    })
    _G.rex.json.decode = function() error("bad json") end
    local bad_list, bad_list_err = a.threads_list(cfg, 5)
    assert(#bad_list == 0 and bad_list_err and bad_list_err:find("unexpected output", 1, true), "undecodable threads list should report an error")
    local bad_search, bad_search_err = a.threads_search(cfg, "zzz-no-codex-title", { limit = 5 })
    assert(#bad_search == 0 and bad_search_err and bad_search_err:find("unexpected output", 1, true), "undecodable threads search should report an error")

    _G.rex.exec, _G.rex.json.decode, _G.rex.ui.pick = prev_exec, prev_decode, prev_pick

    local cfg_default = require("rex_atuin.config").merge({})
    assert(cfg_default.search_rex_titles == true, "expected search_rex_titles default true")
    assert(require("rex_atuin.config").validate_setting("search_rex_titles", "false") == false)
    local default_actions = {}
    local orig_action_fn = _G.rex.action
    _G.rex.action = function(spec) default_actions[spec.name] = spec end
    require("rex_atuin.actions").define(cfg_default)
    _G.rex.action = orig_action_fn
    assert(default_actions.atuin_threads and default_actions.atuin_replay and default_actions.atuin_runbooks and default_actions.atuin_settings, "expected 4 native actions")
    assert(not default_actions.atuin_resume and not default_actions.atuin_switch_harness and not default_actions.atuin_switch_profile and not default_actions.atuin_handoff, "expected non-native/kv_handoff actions hidden by default")

    print("LUA_UNIT_OK")
  '

  # An empty CODEX_HOME: never read the real Codex chat titles of whoever runs this.
  mkdir -p "$FAKE_BIN/no-codex"
  CODEX_HOME="$FAKE_BIN/no-codex" "$LUA_BIN" "$ROOT/tests/reliability_unit.lua" "$ROOT" "$FAKE_BIN/reliability-unit" | tail -n 1
  CODEX_HOME="$FAKE_BIN/no-codex" "$LUA_BIN" "$ROOT/tests/resume_unit.lua" "$ROOT" "$FAKE_BIN/resume-unit" | tail -n 1
  CODEX_HOME="$FAKE_BIN/no-codex" "$LUA_BIN" "$ROOT/tests/actions_unit.lua" "$ROOT" "$FAKE_BIN/actions-unit" | tail -n 1
  CODEX_HOME="$FAKE_BIN/no-codex" "$LUA_BIN" "$ROOT/tests/runbooks_unit.lua" "$ROOT" "$FAKE_BIN/runbooks-unit" | tail -n 1
  CODEX_HOME="$FAKE_BIN/no-codex" "$LUA_BIN" "$ROOT/tests/options_unit.lua" "$ROOT" | tail -n 1
  CODEX_HOME="$FAKE_BIN/no-codex" "$LUA_BIN" "$ROOT/tests/audit_unit.lua" "$ROOT" "$FAKE_BIN/audit-unit" | tail -n 1
  bash "$ROOT/tests/resume_script.sh" "$ROOT" "$FAKE_BIN/resume-script"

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
    local pick_next, pick_calls, last_pick = nil, 0, nil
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
      ui = { pick = function(o)
        pick_calls = pick_calls + 1
        last_pick = o
        return pick_next
      end },
    }
    local cfg = require("rex_atuin.config").merge({ kv_handoff = true })
    require("rex_atuin.actions").define(cfg)
    local ctx = { session_id = "s", block_id = "b" }
    local function expected_shell_path()
      local s = os.getenv("SHELL")
      if s and s ~= "" then
        local f = io.open(s, "r")
        if f then f:close(); return s end
      end
      for _, c in ipairs({ "/bin/bash", "/usr/bin/bash", "/bin/zsh", "/usr/bin/zsh", "/bin/sh" }) do
        local f = io.open(c, "r")
        if f then f:close(); return c end
      end
      return "/bin/sh"
    end
    local expected_shell = expected_shell_path()

    -- interactive default (no harness, no auto): shows picker with __profile__ first + all harnesses
    pick_calls, pick_next = 0, "__profile__"
    local r = defined.atuin_switch_harness.run(ctx, {})
    assert(pick_calls == 1, "expected picker on default call")
    assert(last_pick.items[1].id == "__profile__", "expected __profile__ first item")
    assert(last_pick.items[1].title == "* Active profile (default): agy/claude-sonnet-5-5-medium", "profile title")
    assert(#last_pick.items == 1 + #cfg.harness_order, "expected profile + all harnesses")
    assert(r.harness == "agy" and r.profile == "default" and r.model == "claude-sonnet-5-5-medium", "profile head via pick")
    local cmd = last_split.layout.options.command
    assert(cmd[1] == expected_shell and cmd[2] == "-lc" and cmd[3] == "exec '\''agy'\'' '\''--model'\'' '\''claude-sonnet-5-5-medium'\''", "wrapped agy model flag")

    -- interactive picker selecting a specific harness
    pick_calls, pick_next = 0, "codex"
    r = defined.atuin_switch_harness.run(ctx, {})
    assert(pick_calls == 1, "expected picker")
    assert(r.harness == "codex" and r.profile == nil and r.model == nil)
    assert(last_split.layout.options.command[3] == "exec '\''codex'\''")

    -- auto = true skips picker and uses active profile head
    pick_calls = 0
    r = defined.atuin_switch_harness.run(ctx, { auto = true })
    assert(pick_calls == 0, "auto=true should skip picker")
    assert(r.harness == "agy" and r.profile == "default" and r.model == "claude-sonnet-5-5-medium", "auto profile head")

    -- auto = true + agy exhausted -> codex (default model adds no flag)
    exhausted["agy/*"] = { ["until"] = future() }
    pick_calls = 0
    r = defined.atuin_switch_harness.run(ctx, { auto = true })
    assert(pick_calls == 0)
    assert(r.harness == "codex" and last_split.layout.options.command[3] == "exec '\''codex'\''", "skip exhausted harness")

    -- expired marks are ignored
    exhausted["agy/*"] = { ["until"] = 1000 }
    r = defined.atuin_switch_harness.run(ctx, { auto = true })
    assert(r.harness == "agy", "expired mark ignored")

    -- explicit harness bypasses picker
    pick_calls = 0
    r = defined.atuin_switch_harness.run(ctx, { harness = "opencode" })
    assert(pick_calls == 0, "explicit harness should bypass picker")
    assert(r.harness == "opencode" and r.profile == nil)

    -- pick = true overrides auto = true
    pick_calls, pick_next = 0, "claude"
    r = defined.atuin_switch_harness.run(ctx, { auto = true, pick = true })
    assert(pick_calls == 1, "pick=true should show picker even with auto=true")
    assert(r.harness == "claude" and r.profile == nil)

    -- profile picker writes active and reports chain
    pick_next = "monitors"
    local sp = defined.atuin_switch_profile.run(ctx, {})
    assert(sp.profile == "monitors" and #sp.chain == 2 and sp.chain[1] == "agy/claude-sonnet-5-5-low", "switch profile")
    assert(last_set[4] == "--namespace" and last_set[5] == "agent-run" and last_set[7] == "active" and last_set[8] == "monitors", "active written")
    sp = defined.atuin_switch_profile.run(ctx, { profile = "default" })
    assert(sp.profile == "default" and last_set[8] == "default")
    print(defined.atuin_switch_profile.run(ctx, { profile = "nope" }).message)

    print("AGENT_RUN_UNIT_OK")
  '

  # atuin_settings pick / input / save / load / reset + edge cases
  mkdir -p "$FAKE_BIN/codex"
  cat > "$FAKE_BIN/codex/session_index.jsonl" <<'EOF'
{"id":"01a275c7-b4b0-70d1-ac6d-f4e7396979ec","thread_name":"Explore simple macOS tiling","updated_at":"2026-12-14T18:20:50Z"}
EOF
  CODEX_HOME="$FAKE_BIN/codex" REX_ATUIN_BIN="$FAKE_BIN/atuin" "$LUA_BIN" -e '
    package.path = "'"$ROOT"'/lua/?.lua;'"$ROOT"'/lua/?/init.lua;" .. package.path
    local defined = {}
    local kv_store = {}
    local pick_queue, input_queue = {}, {}
    local last_pick_spec, last_input_spec = nil, nil
    local kv_offline = false
    local last_split, last_write = nil, nil
    local test_hist_empty = false

    _G.rex = {
      exec = setmetatable({}, { __call = function(_, argv)
        if argv[2] == "kv" then
          if kv_offline then return { ok = false, code = 1, stdout = "", stderr = "atuin offline" } end
          local sub = argv[3]
          if sub == "set" then
            local ns, k, v = argv[5], argv[7], argv[8]
            kv_store[ns .. ":" .. k] = v
            return { ok = true, code = 0, stdout = "", stderr = "" }
          elseif sub == "get" then
            local ns, k = argv[5], argv[6]
            local v = kv_store[ns .. ":" .. k]
            if not v then return { ok = true, code = 0, stdout = "", stderr = "" } end
            return { ok = true, code = 0, stdout = v .. "\n", stderr = "" }
          elseif sub == "delete" then
            local ns, k = argv[5], argv[6]
            kv_store[ns .. ":" .. k] = nil
            return { ok = true, code = 0, stdout = "", stderr = "" }
          elseif sub == "list" then
            local ns = argv[5]
            local out = {}
            for full_k in pairs(kv_store) do
              local key = full_k:match("^" .. ns:gsub("%-", "%%-") .. ":(.+)$")
              if key then out[#out + 1] = key end
            end
            table.sort(out)
            return { ok = true, code = 0, stdout = table.concat(out, "\n"), stderr = "" }
          end
        elseif argv[2] == "search" or (argv[1] == "/usr/bin/env" and argv[4] == "search") then
          if test_hist_empty then return { ok = true, code = 0, stdout = "", stderr = "" } end
          return { ok = true, code = 0, stdout = "1\t2026-12-09 10:00\t1.1s\tpytest -q\0", stderr = "" }
        elseif argv[2] == "threads" and argv[3] == "list" then
          return { ok = true, code = 0, stdout = "", stderr = "" }
        end
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end }),
      log = function() end,
      action = function(spec) defined[spec.name] = spec end,
      call = function(method, params)
        if method == "com.superlogical.terminal.process" then
          return { foreground = { cwd = "/tmp/demo" } }
        elseif method == "com.superlogical.terminal.write" then
          last_write = params
          return {}
        end
        return {}
      end,
      layout = { block = function(spec) return spec end },
      session = {
        new_split = function(spec) last_split = spec; return { block_ids = { "blk-new" } } end,
        new_window = function(spec) last_split = spec; return { block_ids = { "blk-win" } } end,
      },
      ui = {
        pick = function(spec)
          last_pick_spec = spec
          local next_val = table.remove(pick_queue, 1)
          if type(next_val) == "table" then return next_val[1], next_val[2] end
          return next_val
        end,
        input = function(spec)
          last_input_spec = spec
          local next_val = table.remove(input_queue, 1)
          if type(next_val) == "table" then return next_val[1], next_val[2] end
          return next_val
        end,
      },
    }

    local plugin = require("rex_atuin")
    -- Custom init.lua defaults (split_ratio = 0.65)
    local cfg = plugin.setup({ kv_handoff = true, split_ratio = 0.65, history_limit = 5 })
    assert(defined.atuin_settings ~= nil, "atuin_settings action missing")
    assert(defined.atuin_settings.title == "Atuin: Settings" and defined.atuin_settings.category == "Atuin")

    local ctx = { session_id = "ses-1", block_id = "blk-1" }

    -- 1. Interactive pick: change target -> new_window
    pick_queue = { "target", "new_window" }
    local res = defined.atuin_settings.run(ctx, {})
    assert(res.key == "target" and res.value == "new_window", "target update failed")
    assert(cfg.target == "new_window", "live cfg not updated immediately")
    assert(kv_store["rex-atuin:settings/overrides"]:find("\"target\":\"new_window\"", 1, true), "kv not persisted")

    -- Verify top-level picker listed all 6 settings + reset
    local seen_ids = {}
    -- Run once more with cancel to inspect top-level picker items
    pick_queue = { { nil, "cancelled" } }
    assert(defined.atuin_settings.run(ctx, {}) == nil, "cancel should return nil")
    for _, item in ipairs(last_pick_spec.items) do seen_ids[item.id] = item end
    for _, k in ipairs({ "target", "split_direction", "split_side", "split_ratio", "history_limit", "exclude_subagents", "reset" }) do
      assert(seen_ids[k] ~= nil, "missing picker item: " .. k)
    end
    assert(seen_ids.target.title:find("new_window", 1, true), "picker should show effective target")
    assert(seen_ids.target.subtitle:find("%[override%]"), "override tag missing")
    assert(seen_ids.split_ratio.subtitle:find("%[default%]"), "default tag missing")

    -- 2. Interactive pick for split_direction, split_side, split_ratio, exclude_subagents
    pick_queue = { "split_direction", "vertical" }
    defined.atuin_settings.run(ctx, {})
    assert(cfg.split_direction == "vertical")

    pick_queue = { "split_side", "before" }
    defined.atuin_settings.run(ctx, {})
    assert(cfg.split_side == "before")

    pick_queue = { "split_ratio", "0.35" }
    defined.atuin_settings.run(ctx, {})
    assert(cfg.split_ratio == 0.35)

    pick_queue = { "exclude_subagents", "false" }
    defined.atuin_settings.run(ctx, {})
    assert(cfg.exclude_subagents == false)

    -- 3. Interactive input for history_limit
    pick_queue = { "history_limit" }
    input_queue = { "15" }
    res = defined.atuin_settings.run(ctx, {})
    assert(res.key == "history_limit" and res.value == 15 and cfg.history_limit == 15)
    assert(last_input_spec.value == "5", "input should start with the current history_limit")

    -- 4. After a fresh setup() on another machine, the first action loads saved overrides on top of init.lua defaults
    local cfg2 = plugin.setup({ kv_handoff = true, split_ratio = 0.65, history_limit = 5 })
    pick_queue = { { nil, "cancelled" } }
    defined.atuin_settings.run(ctx, {})
    assert(cfg2.target == "new_window" and cfg2.split_direction == "vertical" and cfg2.split_side == "before")
    assert(cfg2.split_ratio == 0.35 and cfg2.history_limit == 15 and cfg2.exclude_subagents == false)

    -- 5. atuin_handoff picker excludes settings/overrides
    kv_store["rex-atuin:handoff/repo"] = "harness=codex\ncwd=/tmp/demo\n"
    pick_queue = { { nil, "cancelled" } }
    defined.atuin_handoff.run(ctx, {})
    for _, item in ipairs(last_pick_spec.items) do
      assert(item.id ~= "settings/overrides", "handoff picker must hide settings/overrides")
    end

    -- 6. Reset via picker clears KV and restores init.lua defaults (split_ratio = 0.65, history_limit = 5)
    pick_queue = { "reset" }
    local rres = defined.atuin_settings.run(ctx, {})
    assert(rres.reset == true and kv_store["rex-atuin:settings/overrides"] == nil, "kv override not deleted")
    assert(cfg2.target == "split" and cfg2.split_direction == "horizontal" and cfg2.split_side == "after")
    assert(cfg2.split_ratio == 0.65 and cfg2.history_limit == 5 and cfg2.exclude_subagents == true)

    -- 7. Validation errors
    local ok1 = pcall(defined.atuin_settings.run, ctx, { key = "bogus", value = "x" })
    assert(not ok1, "expected unknown setting error")
    local ok2 = pcall(defined.atuin_settings.run, ctx, { key = "target", value = "bogus" })
    assert(not ok2, "expected invalid target setting error")
    local ok3 = pcall(defined.atuin_settings.run, ctx, { key = "history_limit", value = "-3" })
    assert(not ok3, "expected invalid history_limit error")

    -- 8. Offline KV still updates live cfg and reports kv_error
    kv_offline = true
    local off = defined.atuin_settings.run(ctx, { key = "split_direction", value = "vertical" })
    assert(cfg2.split_direction == "vertical" and off.kv_error ~= nil, "offline should update live cfg and report kv_error")
    kv_offline = false

    -- 9. Invalid target in split_or_open errors cleanly
    local ok_target, err_target = pcall(defined.atuin_switch_harness.run, ctx, { harness = "codex", target = "bogus" })
    assert(not ok_target and tostring(err_target):find("invalid target", 1, true), "expected invalid target error")

    -- 10. atuin_replay paste vs split + empty history
    pick_queue = { "1", "paste" }
    local rp = defined.atuin_replay.run(ctx, { failed = true })
    assert(rp.pasted == "pytest -q" and last_write and last_write.args and last_write.args.data == "pytest -q", "replay paste failed")
    pick_queue = { "1", "split" }
    defined.atuin_replay.run(ctx, { failed = true })
    assert(last_split and last_split.layout.options.exit.on_completion == false, "replay split should keep_open")
    assert(last_split.layout.options.command[2] == "-lc" and last_split.layout.options.command[3] == "pytest -q", "replay split should not double-wrap -lc")
    test_hist_empty = true
    pick_queue = { { nil, "cancelled" } }
    defined.atuin_replay.run(ctx, {})
    assert(#last_pick_spec.items == 1 and last_pick_spec.items[1].id == "__search__", "an empty folder must still offer the global search")
    local rpe = defined.atuin_replay.run(ctx, { global = true })
    assert(rpe.message and rpe.message:find("no matching Atuin history", 1, true), "empty replay message")

    print("SETTINGS_UNIT_OK")
  '
else
  echo "lua/luajit not on PATH; skipped standalone Lua assertion"
fi
