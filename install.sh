#!/usr/bin/env bash
# Install or update rex-atuin into Rex's plugin directory and wire it into init.lua.
# All logic lives in main(), invoked on the last line, so a truncated `curl | bash`
# download cannot run a half-finished install.
set -euo pipefail

main() {
  case "${1:-}" in
    -h|--help)
      cat <<'USAGE'
Install or update rex-atuin into Rex's plugin directory and wire it into init.lua.
Idempotent: re-running updates the checkout and never duplicates the config block.
  bash install.sh              # latest release tag
  REF=v0.1.5 bash install.sh   # a specific tag/branch/commit
Env: REX_CONFIG_DIR (default ~/.config/rex), REPO_URL (default the GitHub repo).
USAGE
      return 0 ;;
  esac

  local repo_url="${REPO_URL:-https://github.com/andrew-bierman/rex-atuin}"
  local config_dir="${REX_CONFIG_DIR:-$HOME/.config/rex}"
  local plugin_dir="$config_dir/plugins/rex-atuin"
  local init="$config_dir/init.lua"

  command -v git >/dev/null || { echo "git is required" >&2; return 1; }
  command -v atuin >/dev/null || echo "warning: atuin not found on PATH (18.x needed at runtime)" >&2

  mkdir -p "$config_dir/plugins"
  # A usable checkout is its own git top level. An install cut off mid-clone leaves a
  # folder that is not one (git would look in a parent repository instead).
  if [ -d "$plugin_dir" ] &&
    [ "$(git -C "$plugin_dir" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$plugin_dir" && pwd -P)" ] &&
    git -C "$plugin_dir" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    git -C "$plugin_dir" fetch -q --tags origin
  else
    if [ -e "$plugin_dir" ]; then
      local aside
      aside="$plugin_dir.broken.$(date +%s).$$"
      mv "$plugin_dir" "$aside"
      echo "==> $plugin_dir was not a usable checkout (an interrupted install?); moved it to $aside" >&2
    fi
    # Clone beside the target and move it in, so an interrupted clone leaves nothing half-made there.
    local staging="$plugin_dir.clone.$$"
    rm -rf "$staging"
    git clone -q "$repo_url" "$staging" || { rm -rf "$staging"; return 1; }
    mv "$staging" "$plugin_dir"
  fi

  local ref="${REF:-$(git -C "$plugin_dir" -c versionsort.suffix=- tag --list 'v*' --sort=-v:refname | head -n1 || true)}"
  [ -n "$ref" ] || ref="$(git -C "$plugin_dir" symbolic-ref --short -q refs/remotes/origin/HEAD | sed 's#^origin/##' || true)"
  [ -n "$ref" ] || { echo "cannot determine a release tag or default branch; set REF=" >&2; return 1; }

  # A branch name must track origin, or a re-run would stay on the old local commit.
  local target="$ref"
  git -C "$plugin_dir" rev-parse -q --verify "refs/remotes/origin/$ref" >/dev/null && target="origin/$ref"
  git -C "$plugin_dir" -c advice.detachedHead=false checkout -q "$target" ||
    { echo "cannot check out $target in $plugin_dir (local changes there? commit or discard them)" >&2; return 1; }
  echo "==> installed rex-atuin $ref ($(git -C "$plugin_dir" rev-parse --short HEAD)) in $plugin_dir"

  # Match a real require, not a commented-out mention.
  if [ -f "$init" ] && grep -Eq '^[^-]*(plugins\.rex-atuin|rex-atuin/init\.lua)' "$init"; then
    echo "==> init.lua already loads rex-atuin; left unchanged"
  else
    cat >> "$init" <<'LUA'

require("plugins.rex-atuin").setup({
  target = "split", -- "split" | "same_pane" | "new_window"
})
LUA
    echo "==> added the rex-atuin setup block to $init"
  fi

  if command -v rex >/dev/null && [ "$config_dir" = "$HOME/.config/rex" ]; then
    echo "==> rex config check"
    rex config check >/dev/null ||
      { echo "rex config check failed (the setup block, if added, is in $init)" >&2; return 1; }
    echo "    ok. Next: rex config reload"
  else
    echo "==> Next: rex config check && rex config reload"
  fi
}

main "$@"
