# Limitations

- `atuin_switch_profile` and the profile-driven default of `atuin_switch_harness` need an agent-run profile set (see [README.md](../README.md#actions)); both degrade to the picker without one.
- `atuin_handoff` and `atuin_switch_harness` write to your **synced** Atuin KV: the harness, working directory, git branch, Rex session/block IDs, your optional note, and the last `history_limit` shell commands run in that directory. Commands can contain secrets, so lower `history_limit` (or set it to `0`) if that is a concern, and delete a handoff with `atuin kv delete --namespace rex-atuin <key>` (default key: `handoff/<directory-name>`).
- `atuin_handoff`, `atuin_runbooks`, and `atuin_threads` require an Atuin `18.x` binary with `kv`, `scripts`, and `threads` subcommands available on `PATH` (or configured via `atuin_bin`).
- `split` and `same_pane` targets require an active Rex session and block; when invoking from outside a pane, pass `-s <session> target=new_window` (or set `REX_SESSION`).
- `rex.ui.pick` requires a connected Rex client that supports interactive prompts.
