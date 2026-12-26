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
  quoted:*) echo "cd -- /x && claude --session '/s/--it'\\\\''s a dir--/a b.jsonl' --resume abc-123" ;;
  quoteevil:*) echo "cd -- /x && claude '\\\\'' '; touch $DIR/pwned-file; '\\\\'' '" ;;
  subst:*) echo "cd -- /x && claude --resume \"\\\$(touch $DIR/pwned-file)\"" ;;
  amp:*) echo "cd -- /x && amp threads continue T-abc-123" ;;
  broken:*--as-is*) echo "cd -- /x && claude --resume abc-123" ;;
  broken:*) echo "Error: could not reach the sync server" >&2; exit 1 ;;
esac
FAKE
  chmod +x "$DIR/bin/atuin"
}

run() { (cd "$DIR/start" && XDG_CACHE_HOME="$DIR/cache" PATH="$DIR/bin:$PATH" /bin/sh -c "$SCRIPT" rex-atuin "$DIR/bin/atuin" abc-123 </dev/null 2>&1) || true; }

fake_atuin live
out="$(run)"
case "$out" in *"agent args: --resume abc-123 | pwd: $DIR/start"*) ;; *) echo "live chat: expected --as-is fallback in start folder, got: $out" >&2; exit 1 ;; esac

fake_atuin plain
out="$(run)"
case "$out" in *"agent args: --resume abc-123 | pwd: $DIR/start"*) ;; *) echo "plain resume: expected agent in start folder, got: $out" >&2; exit 1 ;; esac

fake_atuin broken
out="$(run)"
case "$out" in *"could not reach the sync server"*"rex-atuin: atuin resume failed"*) ;; *) echo "other failure: expected Atuin's error and no --as-is, got: $out" >&2; exit 1 ;; esac
case "$out" in *"agent args"*) echo "other failure: --as-is fallback ran: $out" >&2; exit 1 ;; esac
if ls "$DIR/cache/rex-atuin/"resume.* >/dev/null 2>&1; then echo "resume left its error file behind" >&2; exit 1; fi

# A cache folder that can't be written must not stop the resume.
if [ "$(id -u)" != 0 ]; then
  mkdir -p "$DIR/ro-cache" "$DIR/tmp"
  chmod 500 "$DIR/ro-cache"
  fake_atuin plain
  out="$( (cd "$DIR/start" && XDG_CACHE_HOME="$DIR/ro-cache" TMPDIR="$DIR/tmp" PATH="$DIR/bin:$PATH" /bin/sh -c "$SCRIPT" rex-atuin "$DIR/bin/atuin" abc-123 </dev/null 2>&1) || true)"
  case "$out" in *"agent args: --resume abc-123 | pwd: $DIR/start"*) ;; *) chmod 700 "$DIR/ro-cache"; echo "read-only cache: expected the agent to start, got: $out" >&2; exit 1 ;; esac
  # Nowhere at all to keep Atuin's error text: still resume, and still show a failure.
  chmod 500 "$DIR/tmp"
  out="$( (cd "$DIR/start" && XDG_CACHE_HOME="$DIR/ro-cache" TMPDIR="$DIR/tmp" PATH="$DIR/bin:$PATH" /bin/sh -c "$SCRIPT" rex-atuin "$DIR/bin/atuin" abc-123 </dev/null 2>&1) || true)"
  case "$out" in *"agent args: --resume abc-123 | pwd: $DIR/start"*) ;; *) chmod 700 "$DIR/ro-cache" "$DIR/tmp"; echo "no writable folder: expected the agent to start, got: $out" >&2; exit 1 ;; esac
  fake_atuin broken
  out="$( (cd "$DIR/start" && XDG_CACHE_HOME="$DIR/ro-cache" TMPDIR="$DIR/tmp" PATH="$DIR/bin:$PATH" /bin/sh -c "$SCRIPT" rex-atuin "$DIR/bin/atuin" abc-123 </dev/null 2>&1) || true)"
  chmod 700 "$DIR/ro-cache" "$DIR/tmp"
  case "$out" in *"could not reach the sync server"*"rex-atuin: atuin resume failed"*) ;; *) echo "no writable folder: expected Atuin's error, got: $out" >&2; exit 1 ;; esac
  if ls "$DIR/tmp/"resume.* >/dev/null 2>&1; then echo "resume left its error file in TMPDIR" >&2; exit 1; fi
fi

fake_atuin evil
out="$(run)"
case "$out" in *"unexpected resume command"*) ;; *) echo "injection: expected refusal, got: $out" >&2; exit 1 ;; esac
if printf "%s\n" "$out" | grep -qx pwned; then echo "injection ran" >&2; exit 1; fi
fake_atuin plainevil
out="$(run)"
case "$out" in *"unexpected resume command"*) ;; *) echo "plain-word injection: expected refusal, got: $out" >&2; exit 1 ;; esac
[ ! -e "$DIR/pwned-file" ] || { echo "plain-word injection ran" >&2; exit 1; }

# Atuin single-quotes a word that needs it (a session file in a folder with a space
# or a quote): it reaches the agent as one argument.
fake_atuin quoted
out="$(run)"
case "$out" in *"agent args: --session /s/--it's a dir--/a b.jsonl --resume abc-123 | pwd: $DIR/start"*) ;; *) echo "quoted word: expected it whole, got: $out" >&2; exit 1 ;; esac
# Quotes arranged so a command sits outside them, and a command substitution.
for mode in quoteevil subst; do
  fake_atuin "$mode"
  out="$(run)"
  case "$out" in *"unexpected resume command"*) ;; *) echo "$mode: expected refusal, got: $out" >&2; exit 1 ;; esac
  [ ! -e "$DIR/pwned-file" ] || { echo "$mode injection ran" >&2; exit 1; }
done
# amp and kiro-cli are agents Atuin resumes too.
printf '#!/bin/sh\necho "amp args: $*"\n' > "$DIR/bin/amp"
chmod +x "$DIR/bin/amp"
fake_atuin amp
out="$(run)"
case "$out" in *"amp args: threads continue T-abc-123"*) ;; *) echo "amp: expected the agent to start, got: $out" >&2; exit 1 ;; esac
echo "RESUME_SCRIPT_OK"
