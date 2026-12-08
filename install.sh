#!/usr/bin/env bash
# Install or update rex-atuin into Rex's plugin directory and wire it into init.lua.
# Idempotent: re-running updates the checkout and never duplicates the config block.
#   bash install.sh              # latest release tag
#   REF=v0.1.5 bash install.sh   # a specific tag/branch/commit
# Env: REX_CONFIG_DIR (default ~/.config/rex), REPO_URL (default the GitHub repo).
set -euo pipefail

case "${1:-}" in
  -h|--help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

REPO_URL="${REPO_URL:-https://github.com/andrew-bierman/rex-atuin}"
CONFIG_DIR="${REX_CONFIG_DIR:-$HOME/.config/rex}"
PLUGIN_DIR="$CONFIG_DIR/plugins/rex-atuin"
INIT="$CONFIG_DIR/init.lua"

command -v git >/dev/null || { echo "git is required" >&2; exit 1; }
command -v atuin >/dev/null || echo "warning: atuin not found on PATH (18.x needed at runtime)" >&2

mkdir -p "$CONFIG_DIR/plugins"
if [ -d "$PLUGIN_DIR/.git" ]; then
  git -C "$PLUGIN_DIR" fetch -q --tags origin
else
  git clone -q "$REPO_URL" "$PLUGIN_DIR"
fi

REF="${REF:-$(git -C "$PLUGIN_DIR" -c versionsort.suffix=- tag --list 'v*' --sort=-v:refname | head -n1)}"
[ -n "$REF" ] || REF="$(git -C "$PLUGIN_DIR" symbolic-ref --short -q refs/remotes/origin/HEAD | sed 's#^origin/##')"
# A branch name must track origin, or a re-run would stay on the old local commit.
TARGET="$REF"
git -C "$PLUGIN_DIR" rev-parse -q --verify "refs/remotes/origin/$REF" >/dev/null && TARGET="origin/$REF"
git -C "$PLUGIN_DIR" -c advice.detachedHead=false checkout -q "$TARGET"
echo "==> installed rex-atuin $REF ($(git -C "$PLUGIN_DIR" rev-parse --short HEAD)) in $PLUGIN_DIR"

if [ -f "$INIT" ] && grep -q 'plugins.rex-atuin' "$INIT"; then
  echo "==> init.lua already loads rex-atuin; left unchanged"
else
  cat >> "$INIT" <<'LUA'

require("plugins.rex-atuin").setup({
  target = "split", -- "split" | "same_pane" | "new_window"
})
LUA
  echo "==> added the rex-atuin setup block to $INIT"
fi

if command -v rex >/dev/null && [ "$CONFIG_DIR" = "$HOME/.config/rex" ]; then
  echo "==> rex config check"; rex config check >/dev/null || { echo "rex config check failed (the setup block, if added, is in $INIT)" >&2; exit 1; }; echo "    ok. Next: rex config reload"
else
  echo "==> Next: rex config check && rex config reload"
fi
