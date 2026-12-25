#!/usr/bin/env bash
# Real Rex + real Atuin, together, nothing faked but the agent programs.
#
# tests/e2e_rex.sh drives a real Rex server with a fake `atuin`; tests/e2e.sh drives a
# real `atuin` with a fake Rex. This suite joins them: a disposable Rex server, the
# real `atuin` binary with its own SQLite history, KV store and daemon in a throwaway
# HOME, real panes, real `ps`, and the plugin from this working tree. It covers the
# flows where the two meet and the failures they recover from.
#
# Needs: rex, atuin 18.x, jq, python3, bash. Never touches the user's Rex or Atuin.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LEAK_ID="server-leak-0000-4000-8000-000000000001"
if [[ "${1:-}" != "--fixture" ]]; then
  command -v atuin >/dev/null || { echo "atuin is required for the real-Atuin E2E suite" >&2; exit 1; }
  # The server alone starts with an agent's session variable, as one started from
  # inside an agent's shell would.
  export REX_E2E_SERVER_ENV="{\"CLAUDE_CODE_SESSION_ID\":\"$LEAK_ID\"}"
  export REX_E2E_TIMEOUT=420
  exec python3 -I "$ROOT/tests/e2e_rex.py" bash "$ROOT/tests/e2e_real.sh" --fixture
fi

if [[ "${REX_TEST_SOCKET:-}" != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" || "$(command -v rex)" != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi

unset ATUIN_SESSION ATUIN_HISTORY_ID
base="$(cd "$HOME" && pwd -P)"
ATUIN="$(command -v atuin)"
case "$ATUIN" in "$base"/*) echo "expected the real atuin, found a fixture shim: $ATUIN" >&2; exit 2 ;; esac
launch_log="$base/launch.log"
ui_log="$base/ui.log"
links_file="$XDG_STATE_HOME/rex-atuin/links.jsonl"
server_init="$XDG_CONFIG_HOME/rex/init.lua"
SID=0123456789abcdef0123456789abcdef
: > "$launch_log"

export REX_ATUIN_PLUGIN_ROOT="$ROOT" REX_ATUIN_FIXTURE="$base" REX_ATUIN_BIN="$ATUIN"

# Atuin in the throwaway HOME: no sync server, daemon only when this suite starts it.
mkdir -p "$XDG_CONFIG_HOME/atuin"
cat > "$XDG_CONFIG_HOME/atuin/config.toml" <<'TOML'
auto_sync = false
update_check = false
sync_address = "http://127.0.0.1:9"
# The first command on a new store creates its databases: on a busy machine that
# takes longer than Atuin's default wait for them.
local_timeout = 60
# Modes a person sets for their own Ctrl-R. The plugin's searches must not inherit
# them: "session" would find nothing at all, "prefix" no word inside a command.
filter_mode = "session"
search_mode = "prefix"
[threads]
enabled = true
[daemon]
enabled = true
autostart = false
TOML

printf 'export PATH="%s/bin:$PATH"\n' "$HOME" > "$HOME/.profile"
# Agent programs: log how they were started, then stay alive like a real agent.
for h in claude codex amp pi; do
  cat > "$HOME/bin/$h" <<EOF
#!/usr/bin/env bash
printf 'HARNESS:%s|ARGS:%s|PWD:%s|KEY:%s\n' "$h" "\$*" "\$PWD" "\${REX_ATUIN_HANDOFF_KEY:-}" >> "$launch_log"
exec sleep 120
EOF
  chmod 700 "$HOME/bin/$h"
done
# An atuin that never answers.
printf '#!/bin/sh\nexec sleep 60\n' > "$HOME/bin/atuin-hang"
chmod 700 "$HOME/bin/atuin-hang"

dir_spaces="$base/dir with spaces"
dir_empty="$base/empty dir"
dir_big="$base/big"
dir_b="$base/projB"
dir_c="$base/projC"
dir_gone="$base/gone"
dir_rm="$base/removed-under-pane"
mkdir -p "$dir_spaces" "$dir_empty" "$dir_big" "$dir_b" "$dir_c" "$dir_gone" "$dir_rm"

SESSIONS=()
daemon_pid=""
lock_pid=""
PASS=0
step="setup"

cleanup() {
  local rc=$?
  trap - EXIT
  set +e +o pipefail # every teardown step runs, whatever an earlier one returns
  if [[ $rc -ne 0 ]]; then
    {
      echo "--- FAILED during: $step"
      echo "--- last action output"; printf '%s\n' "${LAST:-}" | cut -c1-2000
      echo "--- last action stderr"; cut -c1-2000 "$base/act.err" 2>/dev/null
      echo "--- ui.log"; tail -n 25 "$ui_log" 2>/dev/null | cut -c1-400
      echo "--- launch.log"; tail -n 25 "$launch_log" 2>/dev/null | cut -c1-400
      echo "--- links.jsonl"; tail -n 10 "$links_file" 2>/dev/null | cut -c1-600
    } >&2
  fi
  chmod 600 "$links_file" 2>/dev/null || true
  [[ -n "$lock_pid" ]] && kill "$lock_pid" 2>/dev/null || true
  local s
  for s in "${SESSIONS[@]:-}"; do
    [[ -n "$s" ]] && rex session kill "$s" >/dev/null 2>&1 || true
  done
  # The runner fails the suite if a session outlives it.
  for s in $(seq 1 50); do
    [[ "$(rex session ls --json 2>/dev/null | jq '.sessions | length')" == 0 ]] && break
    sleep 0.1
  done
  [[ $rc -ne 0 ]] && rex session ls --json 2>&1 | jq -c '[.sessions[] | {label, session_id}]' >&2
  if [[ -n "$daemon_pid" ]]; then
    kill -9 "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

pass() {
  PASS=$((PASS + 1))
  printf 'PASS [%d] %s\n' "$PASS" "$1"
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# new_session NAME CWD [COMMAND...]: sets S (session) and B (first block).
new_session() {
  local name="$1" cwd="$2" created
  shift 2
  created="$(rex session new "$name" -c "$cwd" --shell=none --json -- "$@")"
  S="$(jq -er '.session_id' <<< "$created")"
  B="$(jq -er '.initial_windows[0].block_ids[0]' <<< "$created")"
  SESSIONS+=("$S")
}

CUR_S="" CUR_B="" LAST=""
use() { CUR_S="$1"; CUR_B="$2"; }

# act PICKS INPUTS ACTION [KEY=VALUE...]: runs an action from the plugin in this
# working tree with scripted pickers; the JSON result lands in LAST.
act() {
  local picks="$1" inputs="$2" action="$3"
  shift 3
  step="$action $*"
  LAST="$(REX_ATUIN_E2E_PICKS="$picks" REX_ATUIN_E2E_INPUTS="$inputs" \
    rex "do" -s "$CUR_S" -b "$CUR_B" "$ROOT/tests/e2e_rex_init.lua" --action "$action" "$@" --json 2>"$base/act.err")" ||
    fail "$action $* exited non-zero: $LAST $(cat "$base/act.err")"
}

# act_fails ...: the same, for an action expected to be refused; its error lands in LAST.
act_fails() {
  local picks="$1" inputs="$2" action="$3"
  shift 3
  step="$action $* (expected to fail)"
  if LAST="$(REX_ATUIN_E2E_PICKS="$picks" REX_ATUIN_E2E_INPUTS="$inputs" \
    rex "do" -s "$CUR_S" -b "$CUR_B" "$ROOT/tests/e2e_rex_init.lua" --action "$action" "$@" --json 2>"$base/act.err")"; then
    fail "$action $* succeeded but should have been refused: $LAST"
  fi
  LAST="$(cat "$base/act.err")"
}

# server_act ACTION [KEY=VALUE...]: runs an action the server loaded from its own config.
server_act() {
  step="server $*"
  LAST="$(rex "do" -s "$CUR_S" -b "$CUR_B" "$@" --json 2>"$base/act.err")" || fail "server action $* exited non-zero: $LAST $(cat "$base/act.err")"
}

want() {
  jq -e "$1" <<< "$LAST" >/dev/null || fail "expected jq '$1' to hold for: $LAST"
}

wait_for_line() {
  local line="$1" i
  for i in $(seq 1 300); do
    grep -Fxq -- "$line" "$launch_log" && return 0
    sleep 0.1
  done
  fail "timed out waiting for launch.log line: $line"
}

wait_for_text() {
  local text="$1" i
  for i in $(seq 1 300); do
    grep -Fq -- "$text" "$launch_log" && return 0
    sleep 0.1
  done
  fail "timed out waiting for launch.log text: $text"
}

# The ids the last picker offered (the first 12), comma separated.
last_pick_ids() {
  grep '^PICK:' "$ui_log" | tail -n 1 | sed -E 's/^.*\[([^]]*)\]=>[^]]*$/\1/'
}

record() { # record EXIT COMMAND, in the current folder
  local id
  # (Atuin notes on stderr that no daemon is running and saves locally.)
  id="$(ATUIN_SESSION=$SID "$ATUIN" history start -- "$2" 2>"$base/record.err")" && [[ -n "$id" ]] ||
    fail "atuin history start failed: $(cut -c1-600 "$base/record.err")"
  ATUIN_SESSION=$SID "$ATUIN" history end --exit "$1" "$id" 2>"$base/record.err" ||
    fail "atuin history end failed: $(cut -c1-600 "$base/record.err")"
}

kv() { "$ATUIN" kv "$@"; }

# kv_has KEY GREP_ARGS...: the saved value has a matching line. (grep reads all of
# it: a reader that stops early would break atuin's pipe.)
kv_has() {
  local key="$1" value
  shift
  value="$(kv get --namespace rex-atuin "$key")"
  grep "$@" <<< "$value" >/dev/null
}

wait_for_capture() { # wait_for_capture SESSION BLOCK TEXT
  local i
  for i in $(seq 1 300); do
    [[ "$(rex capture -s "$1" -b "$2" 2>/dev/null)" == *"$3"* ]] && return 0
    sleep 0.1
  done
  fail "timed out waiting for pane text: $3"
}

# ---------------------------------------------------------------------------
# 1. History: real `atuin history` rows through the real picker path into real panes
# ---------------------------------------------------------------------------
step="seed history"
CMD_QUOTES='printf '"'"'Q:%s\n'"'"' "it'"'"'s \"q\" 🎄" >> "$HOME/launch.log"'
CMD_MULTI=$'for f in a b; do\n  printf \'ML:%s\\n\' "$f" >> "$HOME/launch.log"\ndone'
CMD_TAB=$'printf \'TAB:[%s]\\n\' \'a\tb\' >> "$HOME/launch.log"'
CMD_CTRL=$'printf \'CTRL:%s\\n\' ran >> "$HOME/launch.log"\x0f'
(
  cd "$dir_spaces"
  record 0 "$CMD_QUOTES"
  record 0 "$CMD_MULTI"
  record 0 "$CMD_TAB"
  record 0 "$CMD_CTRL"
  record 1 "false e2e-failing-command"
  # Started and never ended: its shell died, or it is still running.
  ATUIN_SESSION=$SID "$ATUIN" history start -- "sleep 999 e2e-orphan-command" >/dev/null 2>&1
)

new_session real-spaces "$dir_spaces" sleep 600; s_spaces=$S b_spaces=$B
new_session real-empty "$dir_empty" sleep 600; s_empty=$S b_empty=$B

use "$s_spaces" "$b_spaces"
act "1,split" "" atuin_replay query=Q:
want '.mode == "split" and (.block_id | type == "string")'
wait_for_line "Q:it's \"q\" 🎄"
act "1,split" "" atuin_replay query=ML:
wait_for_line "ML:a"
wait_for_line "ML:b"
act "1,split" "" atuin_replay query=TAB:
wait_for_line $'TAB:[a\tb]'
pass "history from the real Atuin store runs byte-exact in a split (quotes, emoji, several lines, a tab, a folder with spaces)"

act "__CANCEL__" "" atuin_replay
[[ "$(last_pick_ids)" == "__search__,6,5,4,3,2,1" ]] || fail "history should be offered newest first, offered: $(last_pick_ids)"
act "6,paste" "" atuin_replay
want '.pasted == "sleep 999 e2e-orphan-command"'
act "1,paste" "" atuin_replay
want '.pasted | startswith("printf")'
pass "the history picker puts the newest command on top, under the user's own session/prefix search modes"

act_fails "1,split" "" atuin_replay query=Q: target=bogus
grep -Fq "invalid target: bogus" <<< "$LAST" || fail "a bad target should be refused clearly, got: $LAST"
pass "a mistyped target is refused by name"

act "__CANCEL__" "" atuin_replay failed=true
[[ "$(last_pick_ids)" == "__search__,1" ]] || fail "failed=true should offer one failed command, offered: $(last_pick_ids)"
act "1,paste" "" atuin_replay failed=true
want '.pasted == "false e2e-failing-command"'
pass "failed-only history lists the exit-1 command and leaves out one that never finished"

use "$s_empty" "$b_empty"
act "__CANCEL__" "" atuin_replay
[[ "$(last_pick_ids)" == "__search__" ]] || fail "an empty folder should offer only the global search, offered: $(last_pick_ids)"
act "" "" atuin_replay query=zzz-no-such-command
want '.message | test("no matching Atuin history in ")'
act "" "" atuin_replay query=zzz-no-such-command global=true
want '.message == "no matching Atuin history"'
act "__search__,1,split" "Q:" atuin_replay
want '.mode == "split"'
pass "a folder with no history offers the global search, and no match is a message, not an error"

# A real interactive shell, for typing and pasting.
new_session real-bash "$dir_spaces" env PS1='E2E-READY> ' bash --norc --noprofile -i; s_bash=$S b_bash=$B
wait_for_capture "$s_bash" "$b_bash" "E2E-READY>"
use "$s_bash" "$b_bash"
: > "$launch_log"
act "1,split" "" atuin_replay query=TAB: target=same_pane
want '.mode == "same_pane"'
wait_for_line $'TAB:[a\tb]'
pass "same_pane types a command with a tab without the shell swallowing the tab"

: > "$launch_log"
act "1,paste" "" atuin_replay query=TAB:
sleep 0.5
[[ ! -s "$launch_log" ]] || fail "paste (no Enter) ran the command: $(cat "$launch_log")"
rex send-key -s "$s_bash" -b "$b_bash" enter >/dev/null
wait_for_line $'TAB:[a\tb]'
pass "paste keeps a tab and waits for Enter"

: > "$launch_log"
act "1,paste" "" atuin_replay query=CTRL:
sleep 0.7
[[ ! -s "$launch_log" ]] || fail "pasting a command with a control byte ran it without Enter: $(cat "$launch_log")"
rex send-key -s "$s_bash" -b "$b_bash" enter >/dev/null
wait_for_line "CTRL:ran"
pass "a control byte in a pasted command cannot run it before Enter"

# ---------------------------------------------------------------------------
# 2. Settings and handoffs in the real Atuin KV store
# ---------------------------------------------------------------------------
use "$s_spaces" "$b_spaces"
act "" "" atuin_settings key=history_limit value=3
want '.value == 3 and .kv_error == null'
act "split_direction,vertical" "" atuin_settings
want '.value == "vertical" and .kv_error == null'
kv get --namespace rex-atuin settings/overrides | jq -e '.history_limit == 3 and .split_direction == "vertical"' >/dev/null ||
  fail "settings did not reach the real KV store"
act "" "" atuin_settings reset=true
want '.reset == true and .settings.history_limit == 8'
[[ -z "$(kv get --namespace rex-atuin settings/overrides)" ]] || fail "reset left settings/overrides in KV"
pass "settings round-trip through the real Atuin KV store and reset removes the key"

kv set --namespace rex-atuin --key settings/overrides 'not json at all'
act "" "" atuin_settings key=history_limit value=5
want '.value == 5 and (.kv_error | test("could not be read")) and (.message | test("not saved"))'
[[ "$(kv get --namespace rex-atuin settings/overrides)" == "not json at all" ]] || fail "unreadable synced settings were overwritten"
kv delete --namespace rex-atuin settings/overrides
pass "synced settings that cannot be read are never overwritten"

: > "$launch_log"
act "" "" atuin_switch_harness harness=codex "note=first line
cwd=/evil/injected
harness=claude"
want '.harness == "codex" and .handoff_key == "handoff/dir with spaces" and .handoff_error == null'
wait_for_line "HARNESS:codex|ARGS:|PWD:$dir_spaces|KEY:handoff/dir with spaces"
kv_has "handoff/dir with spaces" -Fx "cwd=$dir_spaces" || fail "handoff payload lacks the pane folder"
use "$s_empty" "$b_empty"
: > "$launch_log"
act "" "" atuin_handoff "key=handoff/dir with spaces"
want '.resumed == "handoff/dir with spaces" and .mode == "split"'
# The note's own cwd= and harness= lines must not steer the new pane.
wait_for_line "HARNESS:codex|ARGS:|PWD:$dir_spaces|KEY:handoff/dir with spaces"
pass "a handoff saved to real KV reopens its agent in its folder, whatever the note says"

act_fails "" "" atuin_handoff key=-k
grep -Fq "invalid handoff key" <<< "$LAST" || fail "a key starting with - should be refused clearly, got: $LAST"
act_fails "" "" atuin_handoff save=true key=--help
grep -Fq "invalid handoff key" <<< "$LAST" || fail "a key starting with - should be refused clearly, got: $LAST"
act_fails "" "" atuin_handoff key=handoff/never-saved
grep -Fq "handoff not found" <<< "$LAST" || fail "a missing handoff should say so, got: $LAST"
pass "handoff keys Atuin would read as options are refused, and a missing key says so"

act "" "" atuin_settings key=history_limit value=7
want '.value == 7 and .kv_error == null'
act_fails "" "" atuin_handoff key=settings/overrides save=true
grep -Fq "holds the synced settings" <<< "$LAST" || fail "saving a handoff over the settings should be refused, got: $LAST"
act_fails "" "" atuin_handoff key=settings/overrides delete=true
grep -Fq "holds the synced settings" <<< "$LAST" || fail "deleting the settings as a handoff should be refused, got: $LAST"
kv get --namespace rex-atuin settings/overrides | jq -e '.history_limit == 7' >/dev/null || fail "the synced settings changed"
act_fails "" "" atuin_settings key=history_limit value=1e20
grep -Fq "invalid history_limit" <<< "$LAST" || fail "a huge history_limit should be refused, got: $LAST"
act "" "" atuin_settings reset=true
pass "the synced settings key can't be saved or deleted as a handoff, and history_limit is bounded"

# (This pane's folder has no handoff yet, so anything saved below would show.)
[[ -z "$(kv get --namespace rex-atuin "handoff/empty dir")" ]] || fail "handoff/empty dir already exists"
: > "$launch_log"
act_fails "" "" atuin_switch_harness harness=codex target=bogus
grep -Fq "invalid target: bogus" <<< "$LAST" || fail "a bad target should be refused clearly, got: $LAST"
picks_before="$(grep -c '^PICK:' "$ui_log" || true)"
act_fails "" "" atuin_switch_harness harness=typo
grep -Fq "unknown harness: typo" <<< "$LAST" || fail "an unknown harness should be named, got: $LAST"
[[ "$(grep -c '^PICK:' "$ui_log" || true)" == "$picks_before" ]] || fail "an unknown harness opened the picker"
[[ -z "$(kv get --namespace rex-atuin "handoff/empty dir")" ]] || fail "a refused launch still saved a handoff to synced KV"
[[ ! -s "$launch_log" ]] || fail "a refused launch started an agent: $(cat "$launch_log")"
pass "a bad target or unknown harness is refused before anything is saved to synced KV or asked"

# ---------------------------------------------------------------------------
# 2b. Real Atuin scripts: the real list layout, and a real run in a pane
# ---------------------------------------------------------------------------
step="scripts"
use "$s_spaces" "$b_spaces"
act "" "" atuin_runbooks
want '.message | test("no Atuin scripts found")'
cat > "$base/two-words.sh" <<'SCRIPT'
#!/bin/sh
printf 'SCRIPT-RAN:%s\n' "$PWD" >> "$HOME/launch.log"
SCRIPT
printf '#!/bin/sh\necho plain\n' > "$base/plain.sh"
"$ATUIN" scripts new 'e2e two words' --script "$base/two-words.sh" -d 'Appends to the launch log' -t e2e,fleet --no-edit >/dev/null 2>"$base/record.err" ||
  fail "atuin scripts new failed: $(cut -c1-600 "$base/record.err")"
"$ATUIN" scripts new e2e-plain --script "$base/plain.sh" --no-edit >/dev/null 2>"$base/record.err" ||
  fail "atuin scripts new failed: $(cut -c1-600 "$base/record.err")"
act "__CANCEL__" "" atuin_runbooks
offered=",$(last_pick_ids),"
[[ "$offered" == *",e2e two words,"* && "$offered" == *",e2e-plain,"* && "$(tr -cd ',' <<< "$offered" | wc -c)" == 3 ]] ||
  fail "the script picker should offer exactly the two real scripts, offered: $offered"
: > "$launch_log"
act "e2e two words" "" atuin_runbooks
want '.script == "e2e two words" and .mode == "split"'
wait_for_line "SCRIPT-RAN:$dir_spaces"
"$ATUIN" scripts delete 'e2e two words' --force >/dev/null 2>&1
"$ATUIN" scripts delete e2e-plain --force >/dev/null 2>&1
pass "real Atuin scripts (a name with a space, tags, a description) are listed exactly and one runs in a split in the pane's folder"

step="seed big history"
(
  cd "$dir_big"
  record 0 ": $(head -c 100000 /dev/zero | tr '\0' 'x')"
  record 0 ": $(head -c 40000 /dev/zero | tr '\0' 'z')"
)
new_session real-big "$dir_big" sleep 600; s_big=$S b_big=$B
use "$s_big" "$b_big"
act "" "" atuin_handoff save=true key=handoff/big
want '.saved == "handoff/big"'
big_bytes="$(kv get --namespace rex-atuin handoff/big | wc -c)"
[[ "$big_bytes" -gt 100 && "$big_bytes" -lt 20000 ]] || fail "handoff with huge history commands is $big_bytes bytes"
kv_has handoff/big -F "(clipped)" || fail "huge history commands were not clipped"
act "" "" atuin_handoff delete=true key=handoff/big
want '.deleted == "handoff/big"'
[[ -z "$(kv get --namespace rex-atuin handoff/big)" ]] || fail "handoff/big still in KV after delete"
pass "a handoff saves when recent history holds 100 KB commands, and delete removes it"

# A writer holds the record store: Atuin gives up after its busy wait.
step="handoff under a locked store"
records_db="$(dirname "$("$ATUIN" info | sed -n 's/^client db path: //p')")/records.db"
[[ -f "$records_db" ]] || fail "no Atuin record store at $records_db"
use "$s_spaces" "$b_spaces"
kv set --namespace rex-atuin --key "handoff/dir with spaces" "STALE-PAYLOAD"
python3 -I -c '
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], isolation_level=None, timeout=0)
c.execute("BEGIN EXCLUSIVE")
open(sys.argv[2], "w").write("locked")
time.sleep(60)
' "$records_db" "$base/lock.flag" &
lock_pid=$!
for _ in $(seq 1 50); do [[ -f "$base/lock.flag" ]] && break; sleep 0.1; done
[[ -f "$base/lock.flag" ]] || fail "could not lock the Atuin record store"
: > "$launch_log"
act "" "" atuin_switch_harness harness=codex note=while-locked
kill "$lock_pid" 2>/dev/null || true
wait "$lock_pid" 2>/dev/null || true
lock_pid=""
want '.harness == "codex" and .handoff_key == null and (.handoff_error | test("handoff not saved"))'
wait_for_line "HARNESS:codex|ARGS:|PWD:$dir_spaces|KEY:"
[[ "$(kv get --namespace rex-atuin "handoff/dir with spaces")" == "STALE-PAYLOAD" ]] || fail "locked store: the old payload changed"
act "" "" atuin_switch_harness harness=codex note=after-unlock
want '.handoff_key == "handoff/dir with spaces" and .handoff_error == null'
kv_has "handoff/dir with spaces" -Fx "note=after-unlock" || fail "handoff did not save once the lock was gone"
pass "a locked Atuin store is reported, the new agent is not pointed at a stale handoff, and saving works again after"

# ---------------------------------------------------------------------------
# 3. The plugin loaded by the server itself: config load, binary path, concurrency
# ---------------------------------------------------------------------------
write_server_config() { # write_server_config ATUIN_BIN_LUA_EXPR
  cat > "$server_init" <<EOF
rex.action{ name = "canary_before", title = "Canary before", description = "defined before rex-atuin", run = function() return { ok = true } end }
dofile("$ROOT/init.lua").setup({ atuin_bin = $1, kv_handoff = true, chat_bin = false })
rex.action{ name = "canary_after", title = "Canary after", description = "defined after rex-atuin", run = function() return { ok = true } end }
EOF
}

step="config load with a hung atuin"
write_server_config "\"$HOME/bin/atuin-hang\""
started=$(date +%s)
rex config reload >/dev/null || fail "config reload failed while atuin hangs"
elapsed=$(( $(date +%s) - started ))
[[ "$elapsed" -le 4 ]] || fail "config reload took ${elapsed}s with a hung atuin"
actions_now="$(rex actions)"
for name in canary_before canary_after atuin_replay atuin_threads atuin_settings atuin_handoff; do
  grep -Eq "^$name( |$)" <<< "$actions_now" || fail "action $name missing after loading with a hung atuin: $actions_now"
done
pass "a hung atuin cannot make Rex drop the config: every action still loads, within ${elapsed}s"

step="binary path moves"
mkdir -p "$HOME/.atuin/bin" "$HOME/.local/bin"
ln -s "$ATUIN" "$HOME/.atuin/bin/atuin"
write_server_config '"atuin"'
rex config reload >/dev/null
server_act atuin_settings key=history_limit value=9
want '.value == 9 and .kv_error == null'
mv "$HOME/.atuin/bin/atuin" "$HOME/.local/bin/atuin"
server_act atuin_settings key=history_limit value=10
want '.value == 10 and .kv_error == null'
kv get --namespace rex-atuin settings/overrides | jq -e '.history_limit == 10' >/dev/null || fail "setting not saved after atuin moved"
server_act atuin_settings reset=true
pass "atuin reinstalled in another folder is found again without a config reload"

step="parallel settings"
for round in 1 2 3; do
  server_act atuin_settings reset=true
  pids=()
  for kvp in "split_direction vertical" "split_ratio 0.65" "history_limit 12" "exclude_subagents false"; do
    read -r k v <<< "$kvp"
    rex "do" -s "$CUR_S" -b "$CUR_B" atuin_settings "key=$k" "value=$v" --json > "$base/par.$k.out" 2>&1 &
    pids+=("$!")
  done
  for p in "${pids[@]}"; do wait "$p" || fail "a parallel atuin_settings call failed: $(cat "$base"/par.*.out)"; done
  saved="$(kv get --namespace rex-atuin settings/overrides)"
  jq -e '.split_direction == "vertical" and .split_ratio == 0.65 and .history_limit == 12 and .exclude_subagents == false' <<< "$saved" >/dev/null ||
    fail "round $round: settings changed at the same time lost a key: $saved"
done
server_act atuin_settings reset=true
pass "four settings changed at the same moment all survive (3 rounds)"

# Each `rex do file.lua` is its own Lua state, as a second Rex server would be: only a
# lock outside the process keeps one from writing over another.
step="parallel settings from separate loads"
for round in 1 2; do
  server_act atuin_settings reset=true
  pids=()
  for kvp in "split_direction vertical" "split_ratio 0.65" "history_limit 12" "exclude_subagents false"; do
    read -r k v <<< "$kvp"
    REX_ATUIN_E2E_PICKS="" REX_ATUIN_E2E_INPUTS="" rex "do" -s "$CUR_S" -b "$CUR_B" "$ROOT/tests/e2e_rex_init.lua" \
      --action atuin_settings "key=$k" "value=$v" --json > "$base/par.$k.out" 2>&1 &
    pids+=("$!")
  done
  # One more through the server's own load, at the same moment.
  rex "do" -s "$CUR_S" -b "$CUR_B" atuin_settings key=target value=new_window --json > "$base/par.target.out" 2>&1 &
  pids+=("$!")
  for p in "${pids[@]}"; do wait "$p" || fail "a parallel atuin_settings call failed: $(cat "$base"/par.*.out)"; done
  saved="$(kv get --namespace rex-atuin settings/overrides)"
  jq -e '.split_direction == "vertical" and .split_ratio == 0.65 and .history_limit == 12 and .exclude_subagents == false and .target == "new_window"' <<< "$saved" >/dev/null ||
    fail "round $round: settings changed from separate loads lost a key: $saved $(cat "$base"/par.*.out)"
done
[[ ! -e "$XDG_STATE_HOME/rex-atuin/settings.lock" ]] || fail "the settings lock was left behind"
# A lock left by a change Rex cut off does not stop the next one for long.
mkdir -p "$XDG_STATE_HOME/rex-atuin/settings.lock"
echo 1 > "$XDG_STATE_HOME/rex-atuin/settings.lock/at"
server_act atuin_settings key=history_limit value=11
want '.value == 11 and .kv_error == null'
[[ ! -e "$XDG_STATE_HOME/rex-atuin/settings.lock" ]] || fail "a taken-over settings lock was left behind"
server_act atuin_settings reset=true
pass "five settings changed at once from separate plugin loads all survive, and a stale lock is taken over"

step="mistyped options"
cat > "$server_init" <<CONFIG
rex.action{ name = "canary_before", title = "Canary before", description = "defined before rex-atuin", run = function() return { ok = true } end }
dofile("$ROOT/init.lua").setup({
  atuin_bin = "$ATUIN", kv_handoff = true, chat_bin = false,
  harnesses = { codex = "codex --yolo", mine = { cmd = "mine --flag" } },
  keys = "ctrl+alt+a", harness_order = "claude", chat_days = "abc", picker_rows = "lots",
})
rex.action{ name = "canary_after", title = "Canary after", description = "defined after rex-atuin", run = function() return { ok = true } end }
CONFIG
rex config reload >/dev/null || fail "config reload failed with mistyped options"
actions_now="$(rex actions)"
for name in canary_before canary_after atuin_replay atuin_threads atuin_settings atuin_handoff atuin_switch_harness; do
  grep -Eq "^$name( |$)" <<< "$actions_now" || fail "action $name missing after loading with mistyped options: $actions_now"
done
: > "$launch_log"
server_act atuin_switch_harness harness=codex
want '.harness == "codex" and .mode == "split"'
wait_for_text "HARNESS:codex|ARGS:|PWD:"
server_act atuin_threads
want '.message | test("no captured Atuin threads found")'
write_server_config "\"$ATUIN\""
rex config reload >/dev/null
pass "mistyped options (a harness as text, keys as text, a non-number of days) cost only themselves: the rest of the config loads and the actions run"

# ---------------------------------------------------------------------------
# 4. Chats: real daemon, real threads, real `ps`, the links file
# ---------------------------------------------------------------------------
use "$s_empty" "$b_empty"
act "" "" atuin_threads
want '.message | test("no captured Atuin threads found") and test("daemon")'
act "__CANCEL__" "" atuin_replay
[[ "$(last_pick_ids)" == "__search__" ]] || fail "history stopped working without the daemon"
pass "without the Atuin daemon, Resume says so and history still works"

start_daemon() {
  step="start daemon"
  "$ATUIN" daemon start >> "$base/daemon.log" 2>&1 &
  daemon_pid=$!
  local i
  for i in $(seq 1 100); do
    "$ATUIN" threads list --style json >/dev/null 2>&1 && return 0
    kill -0 "$daemon_pid" 2>/dev/null || fail "the Atuin daemon exited: $(tail -n 20 "$base/daemon.log")"
    sleep 0.1
  done
  fail "the Atuin daemon did not answer: $(tail -n 20 "$base/daemon.log")"
}
start_daemon
act "" "" atuin_threads
want '.message == "no captured Atuin threads found"'
pass "with the daemon up and no chats yet, Resume reports an empty store without an error"

push_thread() { # push_thread SESSION_ID "FOLDER::TEXT"...  (one message each, in its folder)
  local id="$1" n=0 role msg
  shift
  for msg in "$@"; do
    role=user; (( n % 2 )) && role=assistant
    jq -cn --arg t "${msg#*::}" --arg d "${msg%%::*}" --arg id "$n" --arg r "$role" \
      '{v:1,id:$id,role:$r,cwd:$d,content:[{type:"text",text:$t}]}'
    n=$((n + 1))
  done | ATUIN_SESSION=$SID "$ATUIN" threads push --harness claude-code --session "$id" >/dev/null
}
T1=aaaa1111-bbbb-4222-8333-ccccdddd4444
T2=aaaa1111-eeee-4555-8666-ffff00007777
T3=0123abcd-0123-4bcd-8123-abcd0123abcd
T4=MixedCase-ABCdef-123456
step="push threads"
push_thread "$T1" "$dir_spaces::Investigate the spaces folder" "$dir_spaces::Checkpoint one"
# The chat moves on to another folder: Atuin's own cwd for it becomes projC.
push_thread "$T2" "$dir_b::Started in projB" "$dir_b::ok" "$dir_c::later, from projC" "$dir_c::ok"
push_thread "$T3" "$dir_gone::A chat whose folder goes away" "$dir_gone::ok"
push_thread "$T4" "$dir_b::A chat with capitals in its ID" "$dir_b::ok"
"$ATUIN" threads list --style json | jq -e --arg c "$dir_c" 'any(.[]; .cwd == $c)' >/dev/null ||
  fail "expected Atuin to record projC as the moved chat's folder"
rmdir "$dir_gone"
"$ATUIN" threads list --style json | jq -e 'length == 4' >/dev/null || fail "expected 4 real threads"

act "__CANCEL__" "" atuin_threads
offered="$(last_pick_ids)"
for t in "$T1" "$T2" "$T3" "$T4"; do
  [[ ",$offered," == *",$t,"* ]] || fail "the Resume picker does not offer $t: $offered"
done
pass "the Resume picker lists every real thread"

: > "$launch_log"
act "" "" atuin_threads "id=$T1" as_is=true
want ".thread_id == \"$T1\" and .mode == \"split\" and .cwd == \"$dir_spaces\""
wait_for_line "HARNESS:claude|ARGS:--resume $T1|PWD:$dir_spaces|KEY:"
pass "a real thread resumes through real \`atuin resume --print\` in its folder"

act "" "" atuin_threads "id=$T2" as_is=true
want ".cwd == \"$dir_b\" and .note == null"
wait_for_line "HARNESS:claude|ARGS:--resume $T2|PWD:$dir_b|KEY:"
pass "a chat resumes where it started, not in the last folder it used"

act "" "" atuin_threads "id=$T3" as_is=true
want ".cwd == \"$dir_empty\" and (.note | test(\"no longer exists\"))"
wait_for_line "HARNESS:claude|ARGS:--resume $T3|PWD:$dir_empty|KEY:"
pass "a chat whose start folder is gone resumes in this pane's folder and says why"

act "" "" atuin_threads id=aaaa1111
want '.message | test("^2 chats have an ID starting with aaaa1111")'
act "" "" atuin_threads id=aaaa1111-b as_is=true
want ".thread_id == \"$T1\""
act "" "" atuin_threads id=ffffffff0000
want '.message == "no chat with ID ffffffff0000"'
pass "an ID prefix two chats share asks for more of the ID; a unique prefix resumes; an unknown ID says so"

act "" "" atuin_threads "id=$T4" as_is=true
want ".thread_id == \"$T4\" and .mode == \"split\""
wait_for_line "HARNESS:claude|ARGS:--resume $T4|PWD:$dir_b|KEY:"
pass "an ID with capital letters resumes"

act "__CANCEL__" "" atuin_threads query=Checkpoint
offered="$(last_pick_ids)"
[[ ",$offered," == *",$T1,"* && ",$offered," != *",$T2,"* ]] || fail "a search for a word only one chat holds offered: $offered"
act "__CANCEL__" "" atuin_threads workspace=/
offered="$(last_pick_ids)"
for t in "$T1" "$T2" "$T4"; do
  [[ ",$offered," == *",$t,"* ]] || fail "workspace=/ holds every folder but does not offer $t: $offered"
done
act "__CANCEL__" "" atuin_threads "workspace=$dir_spaces"
[[ "$(last_pick_ids)" == "$T1" ]] || fail "workspace=<folder> should offer only that folder's chat, offered: $(last_pick_ids)"
pass "Resume searches real conversation text, and workspace= narrows to a folder (/ included)"

act_fails "" "" atuin_threads "id=$T1" fork=true harness=codex
grep -Fq "cannot combine fork with harness" <<< "$LAST" || fail "fork with harness should be refused, got: $LAST"
act_fails "" "" atuin_threads "id=$T1" "harness=Bad Name"
grep -Fq "invalid destination harness" <<< "$LAST" || fail "a bad harness name should be refused, got: $LAST"
act_fails "" "" atuin_threads "id=$T1" as_is=true target=bogus
grep -Fq "invalid target: bogus" <<< "$LAST" || fail "a bad target should be refused, got: $LAST"
pass "Resume refuses fork with harness, a bad harness name and a bad target by name"

# Agents whose resume command is not "<agent> --resume <id>".
step="amp and pi threads"
T_AMP=T-0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d
T_PI=0f1e2d3c-4b5a-4697-8877-665544332211
push_thread_as() { # push_thread_as HARNESS SESSION_ID FOLDER TEXT
  jq -cn --arg t "$4" --arg d "$3" '{v:1,id:"0",role:"user",cwd:$d,content:[{type:"text",text:$t}]}' |
    ATUIN_SESSION=$SID "$ATUIN" threads push --harness "$1" --session "$2" >/dev/null
}
push_thread_as amp "$T_AMP" "$dir_b" "An amp chat"
push_thread_as pi "$T_PI" "$dir_spaces" "A pi chat in a folder with spaces"
: > "$launch_log"
act "" "" atuin_threads "id=$T_AMP" as_is=true
want '.mode == "split"'
wait_for_text "HARNESS:amp|ARGS:threads continue $T_AMP|PWD:$dir_b"
act "" "" atuin_threads "id=$T_PI" as_is=true
want '.mode == "split"'
# Atuin quotes pi's session file, whose path holds the folder's spaces.
wait_for_text "HARNESS:pi|ARGS:--session "
grep -F "HARNESS:pi|ARGS:--session " "$launch_log" | grep -Fq "|PWD:$dir_spaces|" || fail "pi did not start in its folder: $(cat "$launch_log")"
pass "amp chats resume, and a pi chat whose session file sits under a folder with spaces"

# A chat changed moments ago with no pane linked to it may be running elsewhere.
act "" "" atuin_threads "id=$T1"
want ".thread_id == \"$T1\" and (.message | test(\"changed just now and no open Rex pane is linked\")) and .mode == null"
pass "a just-changed chat with no linked pane is not resumed twice without as_is"

# --- links: the server started with an agent's variable, so every pane inherits it.
step="server variable leak"
# Every Resume so far ran from a script load (`rex do file.lua`), whose own
# variables are not the server's: those must not have linked the panes either.
if [[ -f "$links_file" ]] && grep -Fq "$LEAK_ID" "$links_file"; then
  fail "a script-loaded Resume linked panes to the chat ID the server merely inherited: $(head -n 3 "$links_file")"
fi
rm -f "$links_file"
write_server_config "\"$ATUIN\""
rex config reload >/dev/null
server_act atuin_threads current=true
if [[ -f "$links_file" ]] && grep -Fq "$LEAK_ID" "$links_file"; then
  fail "panes were linked to the chat ID the server merely inherited: $(cat "$links_file")"
fi
# The panes did inherit it, so the check above is not empty.
pane_env="$(/bin/ps -A -ww -o args= e | grep -F "REX_BLOCK=$b_spaces" || true)"
[[ "$pane_env" == *"CLAUDE_CODE_SESSION_ID=$LEAK_ID"* ]] ||
  fail "the fixture panes did not inherit the server's variable, so this check proves nothing"
pass "a session variable the Rex server itself inherited links no pane to that chat"

step="link lifecycle"
rm -f "$links_file"
new_session real-chat "$dir_b" env "CLAUDE_CODE_SESSION_ID=$T2" sleep 600; s_chat=$S b_chat=$B
use "$s_empty" "$b_empty"
: > "$launch_log"
act "" "" atuin_threads "id=$T2"
want ".focused_block == \"$b_chat\" and .session_id == \"$s_chat\" and .thread_id == \"$T2\""
jq -se --arg c "$T2" --arg b "$b_chat" 'any(.[]; .chat_id == $c and .block_id == $b and .open == true and .source == "env:CLAUDE_CODE_SESSION_ID")' "$links_file" >/dev/null ||
  fail "no open link for the chat pane: $(cat "$links_file")"
jq -se 'all(.[]; (.names | type) == "array" or (.names | type) == "null")' "$links_file" >/dev/null ||
  fail "a link's names is not a list: $(cat "$links_file")"
[[ ! -s "$launch_log" ]] || fail "an open chat was started a second time: $(cat "$launch_log")"
pass "a chat open in another session's pane is found by real ps and focused, not started twice"

step="unreadable links"
if [[ "$(id -u)" != 0 ]]; then
  before="$(wc -l < "$links_file")"
  chmod 000 "$links_file"
  act "" "" atuin_threads current=true
  chmod 600 "$links_file"
  [[ "$(wc -l < "$links_file")" == "$before" && "$before" -ge 1 ]] || fail "an unreadable links file was replaced: $(cat "$links_file")"
  jq -se --arg c "$T2" 'any(.[]; .chat_id == $c)' "$links_file" >/dev/null || fail "the link was lost"
  pass "a links file that cannot be read is left alone, not replaced by an empty one"
fi

step="foreign link lines"
printf '%s\n' '{"block_id":"blk-foreign","chat_id":"chat-foreign","names":"not a list","open":false}' \
  '{"block_id":17,"chat_id":"chat-bad-block"}' '{"torn":' >> "$links_file"
act "__CANCEL__" "" atuin_threads query=projB
jq -se 'all(.[]; (.block_id | type) == "string")' "$links_file" >/dev/null || fail "a malformed link line survived a sweep: $(cat "$links_file")"
jq -se --arg c "$T2" 'any(.[]; .chat_id == $c and .open == true)' "$links_file" >/dev/null || fail "the real link was lost among foreign lines"
pass "link lines another tool wrote badly neither break Resume nor cost the real links"

step="pane closes"
rex session kill "$s_chat" >/dev/null
for _ in $(seq 1 40); do
  rex session ls --json | jq -e --arg s "$s_chat" '.sessions | all(.session_id != $s)' >/dev/null && break
  sleep 0.1
done
: > "$launch_log"
act "" "" atuin_threads "id=$T2"
want ".thread_id == \"$T2\" and .mode == \"split\" and .cwd == \"$dir_b\""
wait_for_line "HARNESS:claude|ARGS:--resume $T2|PWD:$dir_b|KEY:"
jq -se --arg c "$T2" --arg b "$b_chat" 'any(.[]; .chat_id == $c and .block_id == $b and .open == false and (.closed_at | type) == "string")' "$links_file" >/dev/null ||
  fail "the closed pane's link is not marked closed: $(cat "$links_file")"
pass "once its pane closes, the link is marked closed and the chat resumes in a new pane"

step="recorder"
new_session real-chat-2 "$dir_c" env "CLAUDE_CODE_SESSION_ID=$T3" sleep 600; s_chat2=$S b_chat2=$B
rex "do" "$ROOT/recorder.lua" --all --for 6s > "$base/recorder.out" 2>&1 || fail "recorder.lua failed: $(cat "$base/recorder.out")"
jq -se --arg c "$T3" --arg b "$b_chat2" 'any(.[]; .chat_id == $c and .block_id == $b and .open == true)' "$links_file" >/dev/null ||
  fail "the recorder did not link the new chat pane: $(cat "$links_file")"
if grep -Fq "$LEAK_ID" "$links_file"; then fail "the recorder linked panes to the chat ID the server merely inherited"; fi
pass "recorder.lua, run as documented, links a chat pane with no Resume involved, and none to the server's inherited chat ID"

# --- a pane whose folder was removed under it
step="removed folder"
new_session real-removed "$dir_rm" sleep 600; s_rm=$S b_rm=$B
(cd "$dir_rm" && record 0 "echo recorded-before-removal")
rmdir "$dir_rm"
use "$s_rm" "$b_rm"
act "" "" atuin_handoff save=true
want ".saved == \"handoff/removed-under-pane\" and .cwd == \"$dir_rm\""
act "1,paste" "" atuin_replay query=recorded-before-removal
want '.pasted == "echo recorded-before-removal"'
pass "a pane whose folder was removed still finds that folder's history and names its handoff after it"

# --- daemon dies and comes back
step="daemon killed"
use "$s_empty" "$b_empty"
kill -9 "$daemon_pid"
wait "$daemon_pid" 2>/dev/null || true
daemon_pid=""
started=$(date +%s)
act "" "" atuin_threads query=projB
elapsed=$(( $(date +%s) - started ))
want '.message | test("daemon")'
[[ "$elapsed" -le 10 ]] || fail "Resume took ${elapsed}s to report a dead daemon"
act "" "" atuin_settings key=history_limit value=4
want '.value == 4 and .kv_error == null'
act "" "" atuin_settings reset=true
start_daemon
: > "$launch_log"
act "" "" atuin_threads "id=$T4" as_is=true
want ".thread_id == \"$T4\" and .mode == \"split\""
wait_for_line "HARNESS:claude|ARGS:--resume $T4|PWD:$dir_b|KEY:"
pass "a daemon killed with its socket left behind is reported, KV keeps working, and a restarted daemon resumes chats again"

printf 'REAL_E2E_OK (%d checks passed)\n' "$PASS"
