#!/usr/bin/env bash
# The script Atuin: Resume runs in the new pane, against a fake atuin and agent.
set -euo pipefail
ROOT="$1"; DIR="$2"
rm -rf "$DIR"; mkdir -p "$DIR/bin" "$DIR/start"
LUA_BIN="$(command -v lua5.4 || command -v lua || command -v luajit)"
SCRIPT="$("$LUA_BIN" -e 'package.path="'"$ROOT"'/lua/?.lua;"..package.path; io.write(require("rex_atuin.chats").RESUME_SCRIPT)')"

cat > "$DIR/bin/claude" <<'AGENT'
#!/bin/sh
echo "agent args: $* | pwd: $(pwd)"
AGENT
chmod +x "$DIR/bin/claude"

fake_atuin() { # $1 = mode
  cat > "$DIR/bin/atuin" <<FAKE
#!/bin/sh
mode="$1"
case "\$mode:\$*" in
  live:*--as-is*) echo "cd -- /somewhere/last && claude --resume abc-123" ;;
  live:*) echo "Error: this copy has messages sync hasn't got" >&2; exit 1 ;;
  plain:*) echo "restored the thread from sync" >&2; echo "cd -- '/last dir' && claude --resume abc-123" ;;
  evil:*) echo "cd -- /x && claude --resume abc && rm -rf \\\$HOME; echo pwned" ;;
  plainevil:*) echo "cd -- /x && claude --resume abc && touch $DIR/pwned-file" ;;
esac
FAKE
  chmod +x "$DIR/bin/atuin"
}

run() { (cd "$DIR/start" && PATH="$DIR/bin:$PATH" /bin/sh -c "$SCRIPT" rex-atuin "$DIR/bin/atuin" abc-123 2>&1) || true; }

fake_atuin live
out="$(run)"
case "$out" in *"agent args: --resume abc-123 | pwd: $DIR/start"*) ;; *) echo "live chat: expected --as-is fallback in start folder, got: $out" >&2; exit 1 ;; esac

fake_atuin plain
out="$(run)"
case "$out" in *"agent args: --resume abc-123 | pwd: $DIR/start"*) ;; *) echo "plain resume: expected agent in start folder, got: $out" >&2; exit 1 ;; esac

fake_atuin evil
out="$(run)"
case "$out" in *"unexpected resume command"*) ;; *) echo "injection: expected refusal, got: $out" >&2; exit 1 ;; esac
if printf "%s\n" "$out" | grep -qx pwned; then echo "injection ran" >&2; exit 1; fi
fake_atuin plainevil
out="$(run)"
case "$out" in *"unexpected resume command"*) ;; *) echo "plain-word injection: expected refusal, got: $out" >&2; exit 1 ;; esac
[ ! -e "$DIR/pwned-file" ] || { echo "plain-word injection ran" >&2; exit 1; }
echo "RESUME_SCRIPT_OK"
