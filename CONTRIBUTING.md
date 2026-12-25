# Development & Tests

```sh
bash tests/smoke.sh     # rex config check + Lua unit checks against a fake atuin
bash tests/e2e.sh       # real atuin 18.x on Linux in Docker (all 7 actions + edge cases, no network, throwaway HOME)
bash tests/e2e_rex.sh   # isolated disposable real Rex server, fake atuin (all 7 actions end-to-end)
bash tests/e2e_real.sh  # the same disposable Rex server with the real atuin: history, KV, daemon, threads, links
```

`tests/e2e_real.sh` is where the two real programs meet. It needs `rex`, `atuin` 18.x, `jq`, `python3` and `bash`, and runs in a throwaway `HOME` with its own Atuin store and daemon. It covers what a fake on either side can't: commands replayed byte-exact into panes, settings and handoffs in the real KV store (also while the store is locked), chats pushed to a real daemon and resumed through `atuin resume --print`, pane links read from real `ps`, and recovery from a hung `atuin`, a moved binary, a killed daemon and a damaged links file. `mise run e2e-real` runs it.

The e2e run never touches your host's Atuin data.

## Cross-machine thread sync test details

Run `scripts/e2e` with Rex 1.0.1, Atuin and `atuin-server` 18.26.0, Python 3.9+, Bash, Git and `jq`. The encrypted transfer uses a loopback server, two account homes and two private Rex servers. The test checks the converted Codex transcript and intercepts the final CLI invocation before any model runs.

For an opt-in production sync drill run `python3 -I tests/two-box.py SSH_HOST` with a trusted SSH peer and both Atuin daemons running. It streams the checkout's Lua files and test worker to the peer. It creates a synthetic Antigravity thread and history marker in the synced account, deletes its temporary KV key on success, and never prints account data. The thread and marker remain searchable.

# Releasing

Bump `M.version` in [lua/rex_atuin/init.lua](lua/rex_atuin/init.lua) in a PR. After it merges and CI passes on `main`, the `release` job tags that commit `vX.Y.Z` and publishes a GitHub release with generated notes. `install.sh` and Amber version ranges pick up the new tag, so merge a bump only when `main` is ready to ship.
