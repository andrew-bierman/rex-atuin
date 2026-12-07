# rex-atuin

Rex Lua plugin integrating [Atuin](https://github.com/atuinsh/atuin) for seamless coding-harness switching, cross-machine handoffs, repo-scoped history replay, synced runbooks, and captured agent thread resumption.

## Install

1. Clone into Rex's plugin directory:

   ```sh
   git clone https://github.com/andrew-bierman/rex-atuin ~/.config/rex/plugins/rex-atuin
   ```

2. Load it from `~/.config/rex/init.lua`:

   ```lua
   require("plugins.rex-atuin").setup({
     target = "split", -- "split" | "same_pane" | "new_window"
     split_direction = "horizontal", -- "horizontal" | "vertical" (or "right"|"left"|"down"|"up")
     split_side = "after", -- "after" | "before"
     split_ratio = 0.5,
     -- Optional keybindings:
     -- keys = {
     --   atuin_switch_harness = "ctrl+alt+a",
     -- },
   })
   ```

3. Validate and reload Rex:

   ```sh
   rex config check
   rex config reload
   ```

## Actions

- `atuin_switch_harness` — Pick a coding harness (`claude`, `codex`, `opencode`, `gemini`, `agy`), save recent directory Atuin history + git context into `atuin kv`, and open the harness in a new split pane (default) with `REX_ATUIN_HANDOFF_KEY`.
- `atuin_handoff` — Save the current pane's context to `atuin kv`, or resume a synced handoff from another machine.
- `atuin_replay` — Browse directory-scoped Atuin shell history (`all` or `failed=true`) and run in a split pane or paste into the prompt.
- `atuin_runbooks` — Pick and run synced Atuin scripts/runbooks (`atuin scripts list` / `atuin scripts run`).
- `atuin_threads` — Browse and resume captured AI coding threads (`atuin threads list` / `atuin threads resume`).

## Development & Tests

```sh
bash tests/smoke.sh
```
