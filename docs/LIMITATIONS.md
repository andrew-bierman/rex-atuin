# Limitations

- `atuin_switch_profile` and the profile-driven default of `atuin_switch_harness` need an agent-run profile set (see [README.md](../README.md#actions)); both degrade to the picker without one.
- `atuin_handoff` and `atuin_switch_harness` write to your **synced** Atuin KV: the harness, working directory, git branch, Rex session/block IDs, your optional note, and the last `history_limit` shell commands run in that directory. Commands can contain secrets, so lower `history_limit` (or set it to `0`) if that is a concern, and delete a handoff with `atuin kv delete --namespace rex-atuin <key>` (default key: `handoff/<directory-name>`).
- `atuin_handoff`, `atuin_runbooks`, and `atuin_threads` require an Atuin `18.x` binary with `kv`, `scripts`, and `threads` subcommands available on `PATH` (or configured via `atuin_bin`).
- `split` and `same_pane` targets require an active Rex session and block; when invoking from outside a pane, pass `-s <session> target=new_window` (or set `REX_SESSION`).
- `rex.ui.pick` requires a connected Rex client that supports interactive prompts.
- Atuin: Resume links a pane to its chat only for agents that report a resume record to Rex (Claude Code, pi), or that pass a session variable to their child processes (Codex while it runs a command, Grok, OpenCode). Antigravity could not be checked (its quota was used up during testing), so its open panes may only be found by name and folder, labelled as a guess.
- A chat open in another Rex session gets focused inside that session. Rex has no call to switch your app to it, so the result names the session and window.
- `links.jsonl` keeps the newest 2000 links and lives on each machine. A chat that ran on another machine is found through Atuin sync, but its Rex names come only from that machine's file.
- From a Rex app focused on another server's session, Atuin: Resume leaves this machine's links alone, but it still searches this machine's Atuin and checks folders here. Don't run `recorder.lua` with `-S HOST`: it can't tell that the panes are another machine's, and would mark this machine's links closed.
- Pasting a command that spans several lines uses bracketed paste, so the shell doesn't run it line by line. A shell without bracketed paste (such as the Bash 3.2 that macOS ships) runs each line as it arrives.
