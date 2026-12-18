# rex-atuin

Switch a coding session to another agent, or pick it up on another machine, without losing your place. `rex-atuin` uses [Atuin](https://github.com/atuinsh/atuin)'s synced KV, scripts and threads to save a handoff (directory, branch, recent commands and a note), replay this repo's failed commands, run synced runbooks, and resume a captured agent thread in a different harness such as Codex.

![e2e run (demo data)](docs/e2e.png)

## Install

Needs [Atuin](https://github.com/atuinsh/atuin) `18.x` (with `kv`, `scripts`, and `threads`) and Rex `1.0.1+`.

Install with [Amber](https://github.com/rawnly/amber) (recommended):

```sh
amber install andrew-bierman/rex-atuin
```

Add the plugin spec to `~/.config/rex/init.lua` (`main = "rex_atuin"` is required):

```lua
local amber = dofile(os.getenv("HOME") .. "/.local/share/rex/amber/amber.lua")

amber.setup({
  plugins = {
    {
      "andrew-bierman/rex-atuin",
      main = "rex_atuin",
      -- version = "^0.3.0",
      opts = {
        target = "split", -- "split" | "same_pane" | "new_window"
        split_direction = "horizontal", -- "horizontal" | "vertical" (or "right"|"left"|"down"|"up")
        split_side = "after", -- "after" | "before"
        split_ratio = 0.5,
        -- Optional keybindings:
        -- keys = {
        --   atuin_switch_harness = "ctrl+alt+a",
        -- },
      },
    },
  },
})
```

If you installed Amber with Homebrew, replace the `dofile` path with the path printed by `brew info amber-rex` (for example `/opt/homebrew/opt/amber-rex/libexec/amber.lua`). If your `init.lua` already loads `amber` earlier, omit the `local amber = ...` line.

Validate and reload Rex:

```sh
rex config check && rex config reload
```

<details>
<summary>Alternative: install.sh or manual install</summary>

```sh
curl -fsSL https://raw.githubusercontent.com/andrew-bierman/rex-atuin/main/install.sh | bash
rex config reload
```

Or clone to `~/.config/rex/plugins/rex-atuin` and call `require("plugins.rex-atuin").setup({...})` in `~/.config/rex/init.lua`.

</details>

## Usage

Run an action from the Rex command palette (category "Atuin") or with `rex do`:

```sh
rex do atuin_threads limit=15                   # search & resume captured agent threads
rex do atuin_replay failed=true                # browse this directory's failed commands
rex do atuin_runbooks name=deploy-staging      # run a synced Atuin script
rex do atuin_settings                          # view/update synced settings live (no reload)
```

### Continue a conversation on a different machine

Run `atuin sync` on the source after capture and again on the destination. Both clients need the same account and encryption key, with thread capture enabled. The plugin maps paths below your home to the equivalent checkout below the receiving home (it does not copy files).

To import a captured Antigravity conversation into a new Codex session, run `rex do atuin_threads id=THREAD_ID harness=codex` from the resumed checkout (this uses Atuin 18.26's `threads resume --in codex`; omitting `harness=` keeps the native thread).

## Configuration

All `setup(opts)` keys are optional:

| Key | Default | Description |
| --- | --- | --- |
| `atuin_bin` | `$REX_ATUIN_BIN` or `"atuin"` | Path or binary name for the Atuin CLI. |
| `target` | `"split"` | Where to open launched commands: `"split"`, `"same_pane"`, or `"new_window"`. |
| `split_direction` | `"horizontal"` | Split direction: `"horizontal"`, `"vertical"`, or `"right"` / `"left"` / `"down"` / `"up"`. |
| `split_side` | `"after"` | Side for new splits: `"after"` or `"before"`. |
| `split_ratio` | `0.5` | Split ratio (`0.0`..`1.0`; values `> 1` such as `50` are normalized). |
| `history_limit` | `8` | Number of recent directory commands included in saved handoffs. |
| `kv_namespace` | `"rex-atuin"` | Atuin KV namespace used for handoffs. |
| `exclude_subagents` | `true` | Exclude subagent entries when listing Atuin history/threads. |
| `search_rex_titles` | `true` | Match live Rex session and window titles alongside Atuin thread titles. |
| `kv_handoff` | `false` | Opt-in legacy KV handoff / `agent-run` actions. |
| `keys` | `{}` | Map of action name to keybinding passed to `rex.bind`. |
| `harness_order` | `{ "claude", "codex", "opencode", "gemini", "agy" }` | Display order in the `atuin_switch_harness` picker. |
| `harnesses` | Built-in `claude`, `codex`, `opencode`, `gemini`, `agy` | Map of harness key to `{ label, cmd, subtitle }`; merged with defaults. |

## Actions

| Action | Args | Description |
| --- | --- | --- |
| `atuin_threads` | `id?`, `target?`, `limit?`, `workspace?`, `harness?`, `query?`, `fork?` | Search (`atuin threads search` + Codex `session_index.jsonl` + live Rex session/window titles), resume, fork (`--fork`), or continue a thread in another agent (`atuin resume --in`). |
| `atuin_replay` | `failed?`, `target?`, `limit?`, `query?`, `global?` | Search Atuin shell history (`atuin search`) in this directory or globally, then run in a split or paste to the prompt. |
| `atuin_runbooks` | `name?`, `target?` | Pick and run a synced Atuin script (`atuin scripts list` / `atuin scripts run`). |
| `atuin_settings` | `key?`, `value?`, `reset?` | Interactive palette UI to view/update settings in `atuin kv` live without `rex config reload`. |

Optional legacy actions (enabled when `kv_handoff = true`): `atuin_switch_harness`, `atuin_switch_profile`, `atuin_handoff`.

## Docs

- Known limits: [docs/LIMITATIONS.md](docs/LIMITATIONS.md)
- Tests and cross-machine sync drill: [CONTRIBUTING.md](CONTRIBUTING.md)

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
