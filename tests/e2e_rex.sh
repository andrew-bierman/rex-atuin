#!/usr/bin/env bash
# Isolated real-Rex E2E test suite for rex-atuin.
# Boots a disposable local Rex server (never touches the user's live Rex server),
# runs all 7 rex-atuin actions end-to-end, verifies real Rex splits/windows/cwd/env/exit,
# and tears down cleanly.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
if [[ "${1:-}" != "--fixture" ]]; then
  exec python3 -I "$ROOT/tests/e2e_rex.py" bash "$ROOT/tests/e2e_rex.sh" --fixture
fi

if [[ "${REX_TEST_SOCKET:-}" != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" || "$(command -v rex)" != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
base="$(cd "$HOME" && pwd -P)"
repo="$base/demo-repo"
kv_dir="$base/kv"
launch_log="$base/launch.log"
mkdir -p "$repo" "$kv_dir"

git init -q -b main "$repo"
printf 'demo\n' > "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" -c user.name=e2e -c user.email=e2e@example.invalid commit -qm init

cat > "$HOME/.profile" <<EOF
export PATH="$HOME/bin:\$PATH"
EOF
cp "$HOME/.profile" "$HOME/.zprofile"
cp "$HOME/.profile" "$HOME/.zshenv"

# Stateful fake atuin binary backed by $kv_dir
cat > "$HOME/bin/atuin" <<EOF
#!/usr/bin/env bash
set -euo pipefail
KV_DIR="$kv_dir"
LAUNCH_LOG="$launch_log"

key_file() {
  local ns="\$1" k="\$2"
  local safe="\$(printf '%s' "\$k" | sed 's|/|__|g')"
  printf '%s/%s/%s' "\$KV_DIR" "\$ns" "\$safe"
}

case "\${1:-}" in
  kv)
    sub="\${2:-}"
    shift 2
    ns="default"
    key=""
    val=""
    case "\$sub" in
      set)
        while [[ \$# -gt 0 ]]; do
          case "\$1" in
            --namespace|-n) ns="\$2"; shift 2 ;;
            --key|-k) key="\$2"; shift 2 ;;
            *) val="\$1"; shift ;;
          esac
        done
        mkdir -p "\$KV_DIR/\$ns"
        printf '%s' "\$val" > "\$(key_file "\$ns" "\$key")"
        ;;
      get)
        while [[ \$# -gt 0 ]]; do
          case "\$1" in
            --namespace|-n) ns="\$2"; shift 2 ;;
            *) key="\$1"; shift ;;
          esac
        done
        f="\$(key_file "\$ns" "\$key")"
        if [[ ! -f "\$f" ]]; then
          exit 0 # like the real CLI: nothing printed, no error
        fi
        cat "\$f"
        printf '\n'
        ;;
      delete)
        while [[ \$# -gt 0 ]]; do
          case "\$1" in
            --namespace|-n) ns="\$2"; shift 2 ;;
            *) key="\$1"; shift ;;
          esac
        done
        rm -f "\$(key_file "\$ns" "\$key")"
        ;;
      list)
        while [[ \$# -gt 0 ]]; do
          case "\$1" in
            --namespace|-n) ns="\$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [[ ! -d "\$KV_DIR/\$ns" ]] || [[ -z "\$(ls -A "\$KV_DIR/\$ns" 2>/dev/null)" ]]; then
          : # real atuin prints nothing for an empty namespace
        else
          for f in "\$KV_DIR/\$ns"/*; do
            basename "\$f" | sed 's|__|/|g'
          done
        fi
        ;;
    esac
    ;;
  search)
    failed_only=0
    for arg in "\$@"; do
      if [[ "\$arg" = "--exclude-exit" ]]; then failed_only=1; fi
    done
    printf '1\t2026-12-09 10:00\t1.2s\te2e-replay-cmd test ./...\0'
    if [[ "\$failed_only" = "0" ]]; then
      printf '0\t2026-12-09 10:01\t0.2s\tgit status -sb\0'
    fi
    ;;
  scripts)
    case "\${2:-}" in
      list)
        printf 'Available scripts:\n'
        printf -- '- fleet-doctor [tags: fleet,e2e]\n'
        printf '  Description: Run fleet health checks\n'
        ;;
      run)
        shift 2
        if [[ "\${1:-}" == "--" ]]; then shift; fi
        printf 'SCRIPT:%s|PWD:%s\n' "\${1:-}" "\$PWD" >> "\$LAUNCH_LOG"
        exit 0
        ;;
    esac
    ;;
  sync)
    echo SYNC >> "\$LAUNCH_LOG"
    ;;
  resume)
    shift
    if [[ "\${1:-}" == --print ]]; then
      # Atuin: Resume asks for the command. Atuin's own cds to the chat's LAST folder.
      printf 'cd -- /nonexistent/last && codex resume %s\n' "\${@: -1}"
      exit 0
    fi
    printf 'RESUME:%s|PWD:%s\n' "\$*" "\$PWD" >> "\$LAUNCH_LOG"
    exec sleep 60
    ;;
  threads)
    case "\${2:-}" in
      list)
        printf '[{"atuin_id":"thr-rex-1","session_id":"thr-rex-1","harness":"codex","message_count":5,"cwd":"%s","preview":"line one\\\\nline two"}]\n' "$repo"
        ;;
      search)
        printf '[{"session":{"atuin_id":"thr-search-1","session_id":"thr-search-1","harness":"codex","message_count":9,"cwd":"%s","preview":"macos tiling search hit"}}]\n' "$repo"
        ;;
      show)
        exit 1
        ;;
      resume)
        if [[ "\$3" == --in ]]; then
          printf 'CONTINUE:%s:%s\\n' "\$4" "\$5" >> "\$LAUNCH_LOG"
        fi
        printf 'THREAD:%s|PWD:%s\n' "\${3:-}" "\$PWD" >> "\$LAUNCH_LOG"
        exec sleep 60
        ;;
    esac
    ;;
esac
EOF
chmod 700 "$HOME/bin/atuin"

# Stub harness binaries that log argv, PWD, and REX_ATUIN_* env vars then stay alive
for h in agy codex claude opencode gemini; do
  cat > "$HOME/bin/$h" <<EOF
#!/usr/bin/env bash
printf 'HARNESS:%s|ARGS:%s|PWD:%s|KEY:%s|FROM:%s\n' "$h" "\$*" "\$PWD" "\${REX_ATUIN_HANDOFF_KEY:-}" "\${REX_ATUIN_FROM_BLOCK:-}" >> "$launch_log"
exec sleep 60
EOF
  chmod 700 "$HOME/bin/$h"
done

# Stub `e2e-replay-cmd` so `atuin_replay` exits 0 cleanly and logs execution
cat > "$HOME/bin/e2e-replay-cmd" <<EOF
#!/usr/bin/env bash
printf 'REPLAY:e2e-replay-cmd %s|PWD:%s\n' "\$*" "\$PWD" >> "$launch_log"
exit 0
EOF
chmod 700 "$HOME/bin/e2e-replay-cmd"

# Seed agent-run profiles in stateful fake KV
"$HOME/bin/atuin" kv set --namespace agent-run --key profiles \
  '{"default":{"chain":[{"harness":"agy","model":"claude-sonnet-5-5-medium"},{"harness":"codex","model":"default"}]},"fast":{"chain":[{"harness":"gemini","model":"gemini-2.5-flash"},{"harness":"codex","model":"default"}]}}'
"$HOME/bin/atuin" kv set --namespace agent-run --key active default

# Install the candidate with the documented layout. Exercise the generated
# setup under a service PATH where only the fallback can find Atuin.
mkdir -p "$HOME/.local/bin" "$HOME/.atuin/bin"
ln -s "$HOME/bin/atuin" "$HOME/.local/bin/atuin"
ln -s "$HOME/bin/atuin" "$HOME/.atuin/bin/atuin"
REPO_URL="$ROOT" REF="$(git -C "$ROOT" rev-parse HEAD)" REX_CONFIG_DIR="$XDG_CONFIG_HOME/rex" bash "$ROOT/install.sh"
rex config reload
rex actions | awk '$1 ~ /^atuin_/ {n++} END {exit n != 5}'
export REX_ATUIN_PLUGIN_ROOT="$XDG_CONFIG_HOME/rex/plugins/rex-atuin"
export REX_ATUIN_FIXTURE="$base"
export REX_ATUIN_BIN="$HOME/bin/atuin"

session_id=""
cleanup() {
  local rc=$?
  # On failure, show what the pickers were offered and chose.
  if [[ $rc -ne 0 && -f "$base/ui.log" ]]; then
    echo "--- ui.log" >&2
    tail -n 60 "$base/ui.log" >&2
  fi
  if [[ -n "$session_id" ]]; then
    rex session kill "$session_id" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

created="$(rex session new rex-atuin-e2e -c "$repo" --shell=none --json -- sleep 180)"
session_id="$(jq -er '.session_id' <<< "$created")"
origin_block="$(jq -er '.initial_windows[0].block_ids[0]' <<< "$created")"

rex do atuin_settings -s "$session_id" -b "$origin_block" key=split_ratio value=0.35 --json |
  jq -e '.key == "split_ratio" and .value == 0.35'
rex do atuin_settings -s "$session_id" -b "$origin_block" reset=true --json |
  jq -e '.reset == true'

run_action() {
  local picks="$1" inputs="$2" action="$3"
  shift 3
  REX_ATUIN_E2E_PICKS="$picks" REX_ATUIN_E2E_INPUTS="$inputs" \
    rex "do" -s "$session_id" -b "$origin_block" \
    "$ROOT/tests/e2e_rex_init.lua" --action "$action" "$@"
}

has_block() {
  rex block ls -s "$session_id" --json | jq -e --arg id "$1" '.blocks | any(.block_id == $id)' >/dev/null
}

wait_for_log() {
  local pattern="$1"
  local i
  for i in $(seq 1 40); do
    if [[ -f "$launch_log" ]] && grep -Fq "$pattern" "$launch_log"; then
      return 0
    fi
    sleep 0.1
  done
  echo "Timed out waiting for log pattern: $pattern" >&2
  [[ -f "$launch_log" ]] && cat "$launch_log" >&2
  return 1
}

PASS=0
TOTAL=17
pass() {
  PASS=$((PASS + 1))
  printf 'PASS [%d/%d] %s\n' "$PASS" "$TOTAL" "$1"
}

# 1. rex config check reports all 8 actions when kv_handoff=true (the 7 below and atuin_doctor)
check_out="$(rex config check "$ROOT/tests/e2e_rex_init.lua")"
grep -qx 'actions: 8' <<< "$check_out"
pass "rex config check registers all 8 actions"

# 2. atuin_settings interactive pick + input persists to KV
s_dir="$(run_action "split_direction,vertical" "" atuin_settings)"
jq -e '.key == "split_direction" and .value == "vertical"' <<< "$s_dir" >/dev/null
s_ratio="$(run_action "split_ratio,0.65" "" atuin_settings)"
jq -e '.key == "split_ratio" and .value == 0.65' <<< "$s_ratio" >/dev/null
s_lim="$(run_action "history_limit" "12" atuin_settings)"
jq -e '.key == "history_limit" and .value == 12' <<< "$s_lim" >/dev/null
s_sub="$(run_action "exclude_subagents,false" "" atuin_settings)"
jq -e '.key == "exclude_subagents" and .value == false' <<< "$s_sub" >/dev/null
ov_json="$("$HOME/bin/atuin" kv get --namespace rex-atuin settings/overrides)"
jq -e '.split_direction == "vertical" and .split_ratio == 0.65 and .history_limit == 12 and .exclude_subagents == false' <<< "$ov_json" >/dev/null
pass "atuin_settings interactive pick/input persists overrides to KV"

# 3. atuin_switch_harness interactive picker (__profile__) + auto=true both spawn real split pane with cwd + env
sw1="$(run_action "__profile__" "" atuin_switch_harness note="rex-e2e")"
sw1_blk="$(jq -er '.block_id' <<< "$sw1")"
jq -e '.mode == "split" and .harness == "agy" and .model == "claude-sonnet-5-5-medium" and .profile == "default" and .handoff_key == "handoff/demo-repo"' <<< "$sw1" >/dev/null
has_block "$sw1_blk"
wait_for_log "HARNESS:agy|ARGS:--model claude-sonnet-5-5-medium|PWD:$repo|KEY:handoff/demo-repo|FROM:$origin_block"
pass "atuin_switch_harness picker __profile__ spawns real Rex split with profile model, cwd, and handoff env"

sw1_auto="$(run_action "" "" atuin_switch_harness auto=true note="rex-e2e-auto")"
sw1_auto_blk="$(jq -er '.block_id' <<< "$sw1_auto")"
jq -e '.mode == "split" and .harness == "agy" and .model == "claude-sonnet-5-5-medium" and .profile == "default"' <<< "$sw1_auto" >/dev/null
has_block "$sw1_auto_blk"
pass "atuin_switch_harness auto=true spawns real Rex split without picker"

# 4. atuin_switch_harness explicit harness + target=new_window
sw2="$(run_action "" "" atuin_switch_harness harness=codex target=new_window)"
sw2_blk="$(jq -er '.block_id' <<< "$sw2")"
jq -e '.mode == "new_window" and .harness == "codex"' <<< "$sw2" >/dev/null
has_block "$sw2_blk"
wait_for_log "HARNESS:codex|ARGS:|PWD:$repo|KEY:handoff/demo-repo|FROM:$origin_block"
pass "atuin_switch_harness target=new_window spawns real Rex window"

# 5. Invalid target fails cleanly
if bad_out="$(run_action "" "" atuin_switch_harness harness=codex target=bogus 2>&1)"; then
  echo "Expected invalid target error, got: $bad_out" >&2
  exit 1
fi
grep -Fq "invalid target" <<< "$bad_out"
pass "invalid target rejected cleanly"

# 6. atuin_switch_profile interactive pick updates KV active profile
sp="$(run_action "fast" "" atuin_switch_profile)"
jq -e '.profile == "fast" and .first == "gemini/gemini-2.5-flash"' <<< "$sp" >/dev/null
[[ "$("$HOME/bin/atuin" kv get --namespace agent-run active)" = "fast" ]]
pass "atuin_switch_profile switches active profile in KV"

# 7. atuin_handoff save + interactive resume spawns split with cwd + REX_ATUIN_HANDOFF_KEY
hs="$(run_action "" "" atuin_handoff save=true key=handoff/e2e-save note="saved")"
jq -e '.saved == "handoff/e2e-save"' <<< "$hs" >/dev/null
hr="$(run_action "handoff/e2e-save" "" atuin_handoff)"
hr_blk="$(jq -er '.block_id' <<< "$hr")"
jq -e '.resumed == "handoff/e2e-save" and .mode == "split"' <<< "$hr" >/dev/null
has_block "$hr_blk"
pass "atuin_handoff save and interactive resume spawn real Rex split"

# 8. atuin_replay failed=true + split runs command and keeps block alive (exit.on_completion=false)
rp_split="$(run_action "1,split" "" atuin_replay failed=true)"
rp_blk="$(jq -er '.block_id' <<< "$rp_split")"
wait_for_log "REPLAY:e2e-replay-cmd test ./...|PWD:$repo"
sleep 0.4
has_block "$rp_blk"
pass "atuin_replay failed=true split executes command and keeps pane open (exit.on_completion=false)"

# 9. atuin_replay failed=true + paste writes command without spawning a block
before_count="$(rex block ls -s "$session_id" --json | jq '.blocks | length')"
rp_paste="$(run_action "1,paste" "" atuin_replay failed=true)"
jq -e '.pasted == "e2e-replay-cmd test ./..."' <<< "$rp_paste" >/dev/null
after_count="$(rex block ls -s "$session_id" --json | jq '.blocks | length')"
[[ "$before_count" = "$after_count" ]]
pass "atuin_replay paste writes to current pane without creating a new block"

# 10. atuin_runbooks interactive pick runs script and keeps pane open (exit.on_completion=false)
rb="$(run_action "fleet-doctor" "" atuin_runbooks)"
rb_blk="$(jq -er '.block_id' <<< "$rb")"
jq -e '.script == "fleet-doctor" and .mode == "split"' <<< "$rb" >/dev/null
wait_for_log "SCRIPT:fleet-doctor|PWD:$repo"
sleep 0.4
has_block "$rb_blk"
pass "atuin_runbooks runs script in real Rex split and keeps pane open"

# 11. atuin_threads interactive pick resumes thread in real Rex split
th="$(run_action "thr-rex-1,__same__" "" atuin_threads)"
th_blk="$(jq -er '.block_id' <<< "$th")"
jq -e '.thread_id == "thr-rex-1" and .mode == "split"' <<< "$th" >/dev/null
has_block "$th_blk"
wait_for_log "HARNESS:codex|ARGS:resume thr-rex-1|PWD:$repo"
pass "atuin_threads resumes the chat's own agent in its start folder in a real Rex split"

# 11b. atuin_threads interactive search + destination harness picker
ths="$(run_action "__search__,thr-search-1,antigravity" "tiling" atuin_threads)"
ths_blk="$(jq -er '.block_id' <<< "$ths")"
jq -e '.thread_id == "thr-search-1" and .harness == "antigravity" and .mode == "split"' <<< "$ths" >/dev/null
has_block "$ths_blk"
wait_for_log "CONTINUE:antigravity:thr-search-1"
pass "atuin_threads interactive search and destination harness picker work"

run_action "" "" atuin_threads id=remote-thread harness=codex >/dev/null
wait_for_log "CONTINUE:codex:remote-thread"
[[ "$(grep -E '^(SYNC|CONTINUE:)' "$launch_log")" == *$'SYNC\nCONTINUE:codex:remote-thread'* ]]
pass "missing remote thread syncs before a single cross-harness resume"

# 11c. atuin_threads normalizes harness=agy -> antigravity
run_action "" "" atuin_threads id=remote-thread harness=agy >/dev/null
wait_for_log "CONTINUE:antigravity:remote-thread"
pass "atuin_threads normalizes harness=agy to antigravity"

# 11d. atuin_threads interactive fork
thf="$(run_action "thr-rex-1,__fork__" "" atuin_threads)"
thf_blk="$(jq -er '.block_id' <<< "$thf")"
jq -e '.thread_id == "thr-rex-1" and .fork == true and .mode == "split"' <<< "$thf" >/dev/null
has_block "$thf_blk"
wait_for_log "THREAD:--fork|PWD:$repo"
pass "atuin_threads interactive fork passes --fork"

# 12. atuin_settings interactive reset deletes KV key and restores init.lua defaults
sr="$(run_action "reset" "" atuin_settings)"
jq -e '.reset == true and .settings.split_direction == "horizontal" and .settings.split_ratio == 0.5 and .settings.history_limit == 8 and .settings.exclude_subagents == true' <<< "$sr" >/dev/null
# A missing key prints nothing and exits 0, so check the output, not the status.
if [[ -n "$("$HOME/bin/atuin" kv get --namespace rex-atuin settings/overrides)" ]]; then
  echo "Expected settings/overrides to be deleted after reset" >&2
  exit 1
fi
pass "atuin_settings reset clears KV overrides and restores init.lua defaults"

printf 'REX_E2E_OK (%d/%d passed)\n' "$PASS" "$TOTAL"
