# rex-atuin

Rex Lua plugin integrating [Atuin](https://github.com/atuinsh/atuin) for coding-harness switching, cross-machine handoffs, repo-scoped history replay, synced runbooks, and captured agent thread resumption.

## Prerequisites

- [Atuin](https://github.com/atuinsh/atuin) `18.x` with `kv`, `scripts`, and `threads` support
- [Rex](https://www.superlogical.com/rex) `1.0+` (API revision `>= 31`; Amber's CLI requires Rex API revision `>= 18`)

## Install

Install with [Amber](https://github.com/andrew-bierman/amber) (recommended):

```sh
amber install andrew-bierman/rex-atuin
```

Add the plugin spec to `~/.config/rex/init.lua` (specify `main = "rex_atuin"` because the Lua module name differs from the repository name):

```lua
local amber = require("amber")

amber.setup({
  plugins = {
    {
      "andrew-bierman/rex-atuin",
      main = "rex_atuin",
      -- version = "^0.2.0",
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

Validate and reload Rex:

```sh
rex config check
rex config reload
```

<details>
<summary>Alternative: install.sh</summary>

One command installs the latest release into `~/.config/rex/plugins/rex-atuin`, adds the `setup` block to your `init.lua` (only if it isn't there already), and validates the config:

```sh
curl -fsSL https://raw.githubusercontent.com/andrew-bierman/rex-atuin/main/install.sh | bash
rex config reload
```

Or, from a clone: `bash install.sh`. Re-running it updates the plugin and never duplicates the config block. Pin a version with `REF=v0.1.5 bash install.sh`; use another Rex config directory with `REX_CONFIG_DIR=...`.

</details>

<details>
<summary>Manual install</summary>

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

</details>

## Usage

Run an action from the Rex command palette (category "Atuin") or with `rex do`:

```sh
rex do atuin_switch_harness        # hand off to the next available harness
rex do atuin_handoff save=true     # save this pane's context to synced KV
rex do atuin_replay failed=true    # browse this directory's failed commands
rex do atuin_settings              # view/update synced settings live (no reload)
```

See [Actions](#actions) for all seven.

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
| `keys` | `{}` | Map of action name to keybinding passed to `rex.bind`, e.g. `{ atuin_switch_harness = "ctrl+alt+a" }`. |
| `harness_order` | `{ "claude", "codex", "opencode", "gemini", "agy" }` | Display order in the `atuin_switch_harness` picker. |
| `harnesses` | Built-in `claude`, `codex`, `opencode`, `gemini`, `agy` | Map of harness key to `{ label, cmd, subtitle }`; merged with defaults. |

## Actions

| Action | Args | Description |
| --- | --- | --- |
| `atuin_switch_harness` | `harness?`, `target?`, `note?`, `pick?`, `auto?`, `thread?` | **Atuin: New Agent Pane (KV Handoff)** — Save pane context into `atuin kv` and launch a new agent pane with `REX_ATUIN_HANDOFF_KEY` (or continue a thread when `thread=<id>` is passed). With no `harness`, launches the **active [agent-run](https://github.com/andrew-bierman/dotfiles/blob/main/docs/guides/agent-run.md) profile's first non-exhausted entry** (e.g. `agy --model claude-sonnet-5-5-medium`; exhaustion comes from `~/.cache/agent-run/exhausted.json`, `github-copilot/*` skipped). Falls back to the picker when no profile is available; `pick=true` forces the picker. |
| `atuin_switch_profile` | `profile?` | **Atuin: Switch Agent-Run Profile** — Pick the active agent-run profile from `atuin kv` namespace `agent-run` (key `profiles`; offline fallback `~/.config/agent-run/profiles.json`), write key `active`, and show the resulting chain. Optional: needs `rex.json.decode` and a profile set stored under the `agent-run` KV namespace (or the JSON fallback file above). Without profiles, `atuin_switch_harness` just shows the picker. |
| `atuin_handoff` | `key?`, `save?`, `target?`, `note?`, `delete?` | **Atuin: KV Handoff** — Save, open, or delete a synced pane context in `atuin kv` (for AI thread continuation, use `atuin_threads`). |
| `atuin_replay` | `failed?`, `target?`, `limit?`, `query?`, `global?` | **Atuin: Search History** — Search Atuin shell history (`atuin search`) in this directory or globally across all directories/machines, then run in a split or paste to the prompt. |
| `atuin_runbooks` | `name?`, `target?` | **Atuin: Scripts** — Pick and run a synced Atuin script (`atuin scripts list` / `atuin scripts run`). |
| `atuin_threads` | `id?`, `target?`, `limit?`, `workspace?`, `harness?`, `query?`, `fork?` | **Atuin: Resume Thread** — Search (`atuin threads search`), list (`atuin threads list`), resume, fork (`--fork`), or continue a thread in another agent (`atuin resume --in`, normalizing `agy` → `antigravity`, `claude` → `claude-code`). |
| `atuin_settings` | `key?`, `value?`, `reset?` | Interactive palette UI (`rex.ui.pick` / `rex.ui.input`) to view and update `target`, `split_direction`, `split_side`, `split_ratio`, `history_limit`, and `exclude_subagents`, or reset to `init.lua` defaults. Persists overrides as JSON in `atuin kv` (`namespace = kv_namespace`, `key = settings/overrides`), updates the live in-memory config immediately (no `rex config reload` needed), and syncs across machines. |

Examples via `rex do`:

```sh
rex do atuin_switch_harness harness=codex note="investigate failing CI"
rex do atuin_handoff save=true key=handoff/my-repo
rex do atuin_handoff key=handoff/my-repo target=new_window
rex do atuin_replay failed=true limit=20
rex do atuin_replay global=true query="git rebase"
rex do atuin_runbooks name=deploy-staging
rex do atuin_threads limit=15
rex do atuin_threads query="macos tiling" harness=agy
rex do atuin_threads id=THREAD_ID fork=true
rex do atuin_threads id=THREAD_ID harness=codex
rex do atuin_settings key=split_direction value=vertical
rex do atuin_settings reset=true
```

## Limitations

- `atuin_switch_profile` and the profile-driven default of `atuin_switch_harness` need an agent-run profile set (see the action table); both degrade to the picker without one.
- `atuin_handoff` and `atuin_switch_harness` write to your **synced** Atuin KV: the harness, working directory, git branch, Rex session/block IDs, your optional note, and the last `history_limit` shell commands run in that directory. Commands can contain secrets, so lower `history_limit` (or set it to `0`) if that is a concern, and delete a handoff with `atuin kv delete --namespace rex-atuin <key>` (default key: `handoff/<directory-name>`).
- `atuin_handoff`, `atuin_runbooks`, and `atuin_threads` require an Atuin `18.x` binary with `kv`, `scripts`, and `threads` subcommands available on `PATH` (or configured via `atuin_bin`).
- `split` and `same_pane` targets require an active Rex session and block; pass `target=new_window` when invoking from outside a pane.
- `rex.ui.pick` requires a connected Rex client that supports interactive prompts.

## Development & Tests

```sh
bash tests/smoke.sh     # rex config check + Lua unit checks against a fake atuin
bash tests/e2e.sh       # real atuin 18.x on Linux in Docker (all 7 actions + edge cases, no network, throwaway HOME)
bash tests/e2e_rex.sh   # isolated disposable real Rex server on macOS (all 7 actions end-to-end)
```

![e2e run (demo data)](docs/e2e.png)

The e2e run never touches your host's Atuin data. Rex itself is macOS-only, so it covers the Atuin layer (history, KV, scripts), not `rex do`.

## Related projects

Other Rex plugins:

- [rex-markdown](https://github.com/andrew-bierman/rex-markdown): show a Markdown file in a split beside your terminal with live reload.
- [rex-ledger](https://github.com/andrew-bierman/rex-ledger): an activity ledger of the commands run in each pane.
- [rex-composer](https://github.com/andrew-bierman/rex-composer): a multi-line command composer in a split.
- [rex-blocks](https://github.com/andrew-bierman/rex-blocks): keyboard-driven command blocks over ledger data.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE). Forks are welcome; derivative works must remain open source under the same license.

## Continue a conversation on a different machine

Run `atuin sync` on the source after capture and again on the destination. Both clients need the same account and encryption key, with thread capture enabled. Use `atuin_handoff` to save a note and working directory. Resume that key on the other box. The plugin maps paths below your home to the equivalent checkout below the receiving home. It does not copy files.

To import a captured Antigravity conversation into a new Codex session, run `rex do atuin_threads id=THREAD_ID harness=codex` from the resumed checkout. This uses Atuin 18.26's `threads resume --in codex`. Omitting the harness keeps the native thread. A KV handoff alone carries recent shell commands and metadata, not a conversation.

Run `scripts/e2e` with Rex 1.0.1, Atuin and atuin-server 18.26.0, Python 3.9+, Bash, Git and jq. The encrypted transfer uses a loopback server, two account homes and two private Rex servers. The test checks the converted Codex transcript and intercepts the final CLI invocation before any model runs.

For an opt-in production sync drill run `python3 -I tests/two-box.py SSH_HOST` with a trusted SSH peer and both Atuin daemons running. It streams the checkout's Lua files and test worker to the peer. It creates a synthetic Antigravity thread and history marker in the synced account, deletes its temporary KV key on success, and never prints account data. The thread and marker remain searchable.
