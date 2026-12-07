# rex-atuin

Rex plugin integrating [Atuin](https://github.com/atuinsh/atuin) for fast coding-harness switching, synced cross-machine handoffs, repo-scoped history replay, synced runbooks, and AI thread resumption.

## Setup

Add to `~/.config/rex/init.lua`:

```lua
dofile(os.getenv("HOME") .. "/Code/rex-atuin/init.lua").setup({
  target = "split",          -- "split" (same window, new pane) | "same_pane" | "new_window"
  split_direction = "right", -- "right" | "below" | "left" | "above"
  split_ratio = 50,
  history_limit = 8,
  kv_namespace = "rex-atuin",
})
```

## Actions

- `atuin_switch_harness` — Saves recent `atuin search` commands + git context into synced `atuin kv` and opens your chosen harness (`claude`, `codex`, `opencode`, `gemini`, `agy`) in a new split pane in the same window (configurable via `target`).
- `atuin_handoff` — Save the current pane handoff or pick a synced `atuin kv` handoff (even from another machine) and resume it in a new pane.
- `atuin_replay` — Browse Atuin shell history scoped to the current pane's directory (all commands or failures only) and run in a split pane or paste to the prompt.
- `atuin_runbooks` — Pick a synced Atuin script (`atuin scripts list`) and run it in a new split pane.
- `atuin_threads` — Pick a captured coding-agent thread (`atuin threads list`) and resume it in a new split pane.
