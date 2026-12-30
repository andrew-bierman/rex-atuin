# Troubleshooting

When Resume, Scripts, Replay or Settings is not working, run **Atuin: Doctor** from the Rex command palette, or:

```sh
rex do atuin_doctor print=true --json          # every check, problems first
rex do atuin_doctor check=threads --json       # one check
```

It makes the same read-only calls the other actions make and reports each as `ok`, `warn`, `fail` or `info`, with a fix. It changes nothing, and it never prints a command, a chat or the value of a saved setting. It does print file paths, setting names, the first line of `atuin status` and the first line of Atuin's own error messages, so read the report before you post it in an issue.

In the palette the checks open in a picker, problems first. Pick one to print it in full. `print=true` and `check=` skip the picker.

If the action itself is missing, the plugin did not load: run `rex config check`. "module amber not found" means `init.lua` loads Amber with `require("amber")`; use the `dofile` line from the [README](../README.md#install).

## What each check means

| Check | A problem or warning means | Fix |
| --- | --- | --- |
| `binary` | The Rex server can't find or run Atuin, it does not answer, or it is too old. Below 18 is a problem. Below 18.26 is a warning: continuing a chat in another agent (`harness=`) needs it. | See [Atuin runs in my shell but not in Rex](#atuin-runs-in-my-shell-but-not-in-rex), or update Atuin. |
| `subcommands` | This Atuin has no `kv` (Settings), `scripts` (Scripts) or `threads` (Resume). | Update Atuin. |
| `settings` | The synced settings can't be read, are damaged, or hold a value the plugin ignores. Until fixed, actions use the values in `init.lua`. A saved `history_limit` is never used while `init.lua` sets `history_limit = 0`; the check says so without a warning. | For damaged settings, `rex do atuin_settings reset=true`. For an ignored value, set it again in Atuin: Settings. |
| `threads` | A problem: chats can't be listed, most often because the Atuin daemon is not running. A warning: no chat has been captured yet. | See [Resume shows no chats](#resume-shows-no-chats). |
| `history` | A problem: `atuin search` fails. A warning: there is no history yet. | Add Atuin's shell hook (`atuin init`) and open a new shell, or run `atuin import auto`. |
| `sync` | `atuin status` fails, most often because this machine is not logged in, or the sync server does not answer. Everything still works on this machine alone. | `atuin login`, then `atuin sync`. |
| `chat` | Never a problem. Says whether the optional `chat` helper is installed, or turned off with `chat_bin = false`. | None needed. |
| `links` | The file that links panes to chats can't be read, or its folder can't be written. Resume then can't match closed panes to their chats. Where `/bin/test` does not exist the folder is reported as not checked. | Fix the permissions of the path shown, or set `XDG_STATE_HOME` where the Rex server starts. |
| `config` | `keys` names an action that does not exist, or one that needs `kv_handoff = true`, or `harness_order` names a harness that is not in `harnesses`. | Correct `setup()` in `init.lua`, then `rex config reload`. |
| `plugin` | Never a problem. Shows the plugin version and the Lua version. `0.0.0` was installed from a branch, not a release. | None needed. |

"Not checked" on a check means an earlier one explains it: Atuin does not run, lacks the subcommand, or let another call time out. Fix that one first.

## Atuin runs in my shell but not in Rex

The Rex server keeps the `PATH` it was started with, which can lack what your shell's startup files add. The plugin also looks in `~/.atuin/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin` and `~/.cargo/bin`. For any other place, run `command -v atuin` in your shell and give the plugin that path:

```lua
opts = { atuin_bin = "/path/to/atuin" }
```

`REX_ATUIN_BIN` does the same when it is set where the Rex server starts.

## Resume shows no chats

Atuin records agent chats only with threads on, and serves them through its daemon. In Atuin's `config.toml`:

```toml
[threads]
enabled = true

[daemon]
enabled = true
```

Start the daemon (`atuin daemon start`), check it with `atuin daemon status`, and have a new conversation with an agent. For chats from another machine, run `atuin sync` there and then here, with the same account and encryption key on both.
