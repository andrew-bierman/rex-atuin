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
        --   atuin_threads = "ctrl+alt+a",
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
rex do atuin_threads                            # find a chat and go to it (open pane) or resume it
rex do atuin_threads query="miradita codex"     # words combine; agent: host: is:here is:open is:closed
rex do atuin_threads query=0cdb9339             # an exact ID or unique prefix goes straight to the chat
rex do atuin_threads current=true               # which chat is this pane? (lists likely ones if unsure)
rex do atuin_replay failed=true                # browse this directory's failed commands
rex do atuin_replay query=docker global=true   # search history from every directory and machine
rex do atuin_runbooks name=deploy-staging      # run a synced Atuin script
rex do atuin_runbooks tag=ops                  # pick from scripts tagged ops
rex do atuin_runbooks name=deploy-staging vars=env=prod,region=eu  # pass -v pairs, no prompts
rex do atuin_runbooks name=deploy-staging preview=true  # show body, template vars and command, without running
rex do atuin_settings                          # view/update synced settings live (no reload)
```

### Atuin: Resume

One search box finds a chat by any of: the Atuin title, a Rex session, window or pane name (also after the pane closed), a session or thread ID or a prefix of one, a Rex block ID, the folder or repo, the agent, the machine, and words from the conversation. Words combine, so `miradita codex` or `nucbox talus` narrows to chats matching both. Quick filters are in the picker (This folder, Open now, Closed, Agent..., Machine...) and in the text as `agent:codex`, `host:nucbox`, `is:here`, `is:open`, `is:closed`.

- **Open chats** go to their pane instead of starting a second copy.
- **Chats that may still be running** (changed in the last 10 minutes with no linked pane, or linked to a pane that can't be focused) ask before resuming: fork, or resume anyway. With `id=`, pass `as_is=true` to resume anyway.
- **Closed chats** resume in the folder the chat **started** in. Atuin's own `resume` uses the last folder the chat's shell visited. A chat that sync hasn't caught up with is resumed `--as-is`.
- **Another machine's chats** are not resumed here. You get the `rex -S <host> run -- atuin resume <id>` command to run there.
- **The current chat** shows first when its pane reports its ID. Otherwise the picker offers a few likely chats (same pane before, same folder and agent, newest first) and picks none. `current=true` prints them.

**How a pane is linked to its chat.** Agents report a resume record to Rex (OSC 7577): Claude Code and pi do. For agents that don't, the plugin reads the session variable the agent passes to its child processes: `CODEX_THREAD_ID`, `GROK_SESSION_ID`, or `OPENCODE_SESSION_ID`. Rex forgets the record when the pane closes, so the plugin copies each link into `${XDG_STATE_HOME:-~/.local/state}/rex-atuin/links.jsonl`, together with the pane's Rex names. Names are only search text. The link is the Rex block ID paired with the agent's session ID. The plugin records links every time Resume opens. To also record panes that close before you next open Resume, run the optional recorder:

```sh
rex do "${XDG_DATA_HOME:-$HOME/.local/share}/rex/plugins/andrew-bierman/rex-atuin/recorder.lua" --all
```

(With `install.sh`, the file is `~/.config/rex/plugins/rex-atuin/recorder.lua`.)

**Shared with `chat`.** When the dotfiles `chat` helper is installed (`chat_bin`), the Atuin side of the search is `chat list`, so the plugin and `chat` give the same results. `chat` reads the same `links.jsonl`. Without `chat`, the plugin uses Atuin's own full-text search (`atuin threads search`).

### Continue a conversation on a different machine

Run `atuin sync` on the source after capture and again on the destination. Both clients need the same account and encryption key, with thread capture enabled. The plugin maps paths below your home to the equivalent checkout below the receiving home (it does not copy files).

To import a captured Antigravity conversation into a new Codex session, run `rex do atuin_threads id=THREAD_ID harness=codex` from the resumed checkout (this uses Atuin 18.26's `threads resume --in codex`; omitting `harness=` keeps the native thread).

## Configuration

All `setup(opts)` keys are optional. An unknown key or an invalid value is logged as a warning, and an invalid value falls back to its default:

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
| `search_rex_titles` | `true` | Also offer, labelled as a guess, chats in the folder of a live Rex window whose name matches but whose pane reports no chat. |
| `title_as_rex_label` | `false` | Name a window after its chat, only when the Rex label is generic (`shell`, `Window 1a2b3c4d`) and the window holds one chat. Never replaces a name a person chose. |
| `chat_bin` | `"chat"` | The dotfiles `chat` helper used for chat search when installed; `false` uses Atuin only. |
| `chat_days` | `30` | How far back the chat list goes. Search reaches older chats. |
| `picker_rows` | `400` | Most chats shown in the picker before you search. |
| `kv_handoff` | `false` | Opt-in legacy KV handoff / `agent-run` actions. |
| `keys` | `{}` | Map of action name to keybinding passed to `rex.bind`. |
| `harness_order` | `{ "claude", "codex", "opencode", "gemini", "agy" }` | Display order in the `atuin_switch_harness` picker. |
| `harnesses` | Built-in `claude`, `codex`, `opencode`, `gemini`, `agy` | Map of harness key to `{ label, cmd, subtitle }`; merged with defaults. |

## Actions

| Action | Args | Description |
| --- | --- | --- |
| `atuin_threads` | `id?`, `query?`, `agent?`, `host?`, `here?`, `open?`, `closed?`, `current?`, `target?`, `limit?`, `workspace?`, `harness?`, `fork?`, `as_is?` | Find a chat (see [Atuin: Resume](#atuin-resume)), then focus its open pane, resume it in its start folder, fork it (`--fork`), or continue it in another agent (`atuin resume --in`). |
| `atuin_replay` | `failed?`, `target?`, `limit?`, `query?`, `global?` | Search Atuin shell history (`atuin search`) in this directory or globally, then run it (in `target`) or paste it to the prompt. |
| `atuin_runbooks` | `name?`, `target?`, `tag?`, `vars?`, `preview?` | Pick and run a synced Atuin script (`atuin scripts list` / `atuin scripts run`). `tag=` filters the picker by tag; `vars=` passes `-v key=value` pairs (comma/space/semicolon separated, quotes allowed) and skips prompting for those; otherwise template variables found by `atuin scripts get` are prompted for, pre-filled with `\| default(...)` values. `preview=true` returns the script body, detected template vars and the command without running it. |
| `atuin_settings` | `key?`, `value?`, `reset?` | Interactive palette UI to view/update settings in `atuin kv` live without `rex config reload`. |
| `atuin_doctor` | `print?`, `check?` | Say why Resume, Scripts, Replay or Settings is not working, and how to fix it. Changes nothing. See [Troubleshooting](docs/TROUBLESHOOTING.md). |

Each setting is its own KV entry (`settings/<name>`), so saves made at the same time cannot overwrite each other. `settings/overrides` is still written for machines on an older version; where both exist the per-setting entry wins, so update every machine to keep changes flowing both ways.

Optional legacy actions (enabled when `kv_handoff = true`): `atuin_switch_harness`, `atuin_switch_profile`, `atuin_handoff`.

## Docs

- Known limits: [docs/LIMITATIONS.md](docs/LIMITATIONS.md)
- Tests and cross-machine sync drill: [CONTRIBUTING.md](CONTRIBUTING.md)

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
