-- E2E: real atuin 18.x binary inside an isolated container. Demo data only.
-- Exercises both the standalone io.popen path and all 7 Rex actions end-to-end
-- (happy paths + error/edge cases).
package.path = "/repo/lua/?.lua;/repo/lua/?/init.lua;" .. package.path

local config = require("rex_atuin.config")
local a = require("rex_atuin.atuin")

local passed = 0
local function check(name, cond, detail)
  if not cond then
    error("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""), 0)
  end
  passed = passed + 1
  print("ok   " .. name)
end

-- LuaJIT's os.execute returns the exit code (0 is truthy in Lua), Lua 5.2+ returns true.
local function sh(cmd)
  local ok = os.execute(cmd .. " >/dev/null 2>&1")
  assert(ok == true or ok == 0, "setup failed: " .. cmd)
end

local function write_file(path, content)
  local fh = assert(io.open(path, "w"))
  assert(fh:write(content))
  assert(fh:close())
end

-- ===========================================================================
-- Phase 1: Real atuin binary without rex global (io.popen path)
-- ===========================================================================
local cfg = config.merge({})
local demo_dir = "/home/tester/demo-app"
local empty_dir = "/home/tester/empty-dir"
sh("mkdir -p " .. demo_dir .. " " .. empty_dir .. " /home/tester/.cache/agent-run")
sh("cd " .. demo_dir .. " && git init -q")

for _, c in ipairs({ { "go test ./...", 1 }, { "git status -sb", 0 } }) do
  local p = assert(io.popen("cd " .. demo_dir .. " && atuin history start -- '" .. c[1] .. "'"))
  local id = p:read("*l")
  p:close()
  sh(string.format("cd %s && atuin history end --exit %d %s", demo_dir, c[2], id))
end

local hist, err = a.recent_history(cfg, demo_dir, {})
check("recent_history parses real atuin search", hist and #hist >= 2, err)
local failed_hist = a.recent_history(cfg, demo_dir, { failed_only = true })
local has_failed = false
for _, h in ipairs(failed_hist or {}) do
  if h.exit == 1 and h.command == "go test ./..." then has_failed = true end
end
check("recent_history failed_only keeps exit 1 command", has_failed)

-- A command that was started and never ended has exit -1: it did not fail.
local orphan_dir = demo_dir .. "-orphan"
sh("mkdir -p " .. orphan_dir)
sh("cd " .. orphan_dir .. " && atuin history start -- 'sleep 999 orphan'")
local orphan_all = a.recent_history(cfg, orphan_dir, {})
local orphan_failed, orphan_err = a.recent_history(cfg, orphan_dir, { failed_only = true })
check("recent_history sees a command that never ended", #orphan_all == 1 and orphan_all[1].exit == -1)
check("recent_history failed_only leaves out a command that never ended", #orphan_failed == 0 and orphan_err == nil, orphan_err)

-- No match is a quiet exit 1 from atuin, not an error.
local none, none_err = a.recent_history(cfg, demo_dir, { query = "no-such-command-anywhere" })
check("recent_history reports no match as an empty list", #none == 0 and none_err == nil, none_err)

-- A failing command is reported, also under LuaJIT and Lua 5.1 where close() hides the status.
local bad_out, bad_err = a.exec({ "atuin", "no-such-subcommand" })
check("a failing atuin command returns an error on the standalone path", bad_out == nil and bad_err ~= nil)

-- A command that spans lines (and holds a tab) must come back whole.
local multi_dir = demo_dir .. "-multi"
sh("mkdir -p " .. multi_dir)
local multi_cmd = "for f in a b; do\n  echo\t$f\ndone"
local mp = assert(io.popen("cd " .. multi_dir .. " && atuin history start -- " .. a.shell_quote(multi_cmd)))
local mid = mp:read("*l")
mp:close()
sh(string.format("cd %s && atuin history end --exit 0 %s", multi_dir, mid))
local multi_hist, multi_err = a.recent_history(cfg, multi_dir, {})
check("recent_history keeps a multi-line command whole", #multi_hist == 1 and multi_hist[1].command == multi_cmd, multi_err)

local payload = a.build_handoff_payload(cfg, { harness = "codex", cwd = demo_dir, history = hist })
local _, serr = a.kv_set(cfg, "handoff/demo-app", payload)
check("kv_set round-trips through real atuin", serr == nil, serr)
local keys = a.kv_list(cfg)
local found_handoff = false
for _, k in ipairs(keys) do
  if k == "handoff/demo-app" then found_handoff = true end
end
check("kv_list sees saved handoff key", found_handoff)
local got = a.kv_get(cfg, "handoff/demo-app")
check("kv_get returns saved payload", got and got:find("harness=codex", 1, true))

local _, ssave_err = a.settings_save(cfg, { target = "new_window", split_ratio = 0.65, history_limit = 12, exclude_subagents = false })
check("settings_save writes JSON to real atuin kv", ssave_err == nil, ssave_err)
local loaded_ov, sload_err = a.settings_load(cfg)
check("settings_load reads JSON from real atuin kv",
  sload_err == nil and loaded_ov and loaded_ov.target == "new_window" and loaded_ov.split_ratio == 0.65 and loaded_ov.history_limit == 12 and loaded_ov.exclude_subagents == false,
  sload_err)
local _, sreset_err = a.settings_reset(cfg)
check("settings_reset deletes settings/overrides from real atuin kv", sreset_err == nil, sreset_err)
local after_reset = a.settings_load(cfg)
check("settings_load returns no overrides after reset", type(after_reset) == "table" and next(after_reset) == nil)

local scripts, serr2 = a.scripts_list(cfg)
check("scripts_list runs on empty store", scripts ~= nil and #scripts == 0 and serr2 == nil, serr2)
-- No daemon runs in this container, and threads need one: that must come back as an error.
local threads_empty, terr = a.threads_list(cfg, 10)
check("threads_list without a daemon returns no rows and atuin's error", #threads_empty == 0 and terr ~= nil, terr)

-- A real script whose name holds a space, listed by the real CLI.
write_file("/home/tester/two-words.sh", "#!/bin/sh\necho two-words-ran\n")
sh("atuin scripts new 'two words' --script /home/tester/two-words.sh --no-edit")
local real_scripts, rs_err = a.scripts_list(cfg)
local has_two_words = false
for _, s in ipairs(real_scripts) do
  if s.name == "two words" then has_two_words = true end
end
check("scripts_list keeps a real script name with a space", has_two_words, rs_err or (real_scripts[1] and real_scripts[1].name))
sh("atuin scripts delete 'two words' --force")

-- ===========================================================================
-- Phase 2: All 7 actions end-to-end with Rex runtime harness + real atuin
-- ===========================================================================
local function real_exec(argv)
  local cmd = a.join_argv(argv) .. " 2>&1; printf '\\n__RC__:%d' $?"
  local fh, perr = io.popen(cmd, "r")
  if not fh then return nil, tostring(perr) end
  local raw = fh:read("*a") or ""
  fh:close()
  local body, rc = raw:match("^(.*)\n__RC__:(%d+)$")
  rc = tonumber(rc) or 1
  body = body or raw
  return {
    ok = rc == 0,
    code = rc,
    stdout = rc == 0 and body or "",
    stderr = rc ~= 0 and body or "",
  }
end

local defined = {}
local pick_queue, input_queue = {}, {}
local last_pick_spec, last_split, last_window, last_write = nil, nil, nil, nil
local active_cwd = demo_dir
local intercept_exec = nil
local fake_json_decode = nil

local function reset_ui()
  pick_queue, input_queue = {}, {}
  last_pick_spec, last_split, last_window, last_write = nil, nil, nil, nil
end

_G.rex = {
  exec = setmetatable({}, {
    __call = function(_, argv)
      if intercept_exec then
        local handled, r, xerr = intercept_exec(argv)
        if handled then return r, xerr end
      end
      return real_exec(argv)
    end,
  }),
  json = {
    decode = function(text)
      if fake_json_decode then
        local v = fake_json_decode(text)
        if v ~= nil then return v end
      end
      -- Fall back to flat JSON decoder via nil so atuin.lua handles flat objects cleanly
      return nil
    end,
  },
  log = function() end,
  action = function(spec) defined[spec.name] = spec end,
  call = function(method, params)
    if method == "com.superlogical.terminal.process" then
      return { foreground = { cwd = active_cwd } }
    elseif method == "com.superlogical.terminal.write" then
      last_write = params
      return {}
    end
    return {}
  end,
  layout = { block = function(spec) return spec end },
  session = {
    new_split = function(spec) last_split = spec; return { block_ids = { "blk-split" } } end,
    new_window = function(spec) last_window = spec; return { block_ids = { "blk-win" } } end,
  },
  ui = {
    pick = function(spec)
      last_pick_spec = spec
      local v = table.remove(pick_queue, 1)
      if type(v) == "table" then return v[1], v[2] end
      return v
    end,
    input = function(_)
      local v = table.remove(input_queue, 1)
      if type(v) == "table" then return v[1], v[2] end
      return v
    end,
  },
}

local plugin = require("rex_atuin")
local live_cfg = plugin.setup({ kv_handoff = true, split_ratio = 0.65, history_limit = 6 })
local ctx = { session_id = "ses-e2e", block_id = "blk-e2e" }

check("all 7 actions registered",
  defined.atuin_switch_harness and defined.atuin_switch_profile and defined.atuin_handoff
  and defined.atuin_replay and defined.atuin_runbooks
  and defined.atuin_threads and defined.atuin_settings)

-- 1. atuin_settings: save / live update / cross-machine load / reset / offline / invalid
reset_ui()
pick_queue = { "split_direction", "vertical" }
local s1 = defined.atuin_settings.run(ctx, {})
check("atuin_settings pick updates live cfg and real KV", s1.value == "vertical" and live_cfg.split_direction == "vertical")

pick_queue = { "history_limit" }
input_queue = { "14" }
local s2 = defined.atuin_settings.run(ctx, {})
check("atuin_settings input updates history_limit", s2.value == 14 and live_cfg.history_limit == 14)

local reloaded_cfg = plugin.setup({ kv_handoff = true, split_ratio = 0.65, history_limit = 6 })
pick_queue = { { nil, "cancelled" } }
defined.atuin_settings.run(ctx, {})
check("the first action after setup() loads synced overrides from real atuin kv",
  reloaded_cfg.split_direction == "vertical" and reloaded_cfg.history_limit == 14 and reloaded_cfg.split_ratio == 0.65)

pick_queue = { "reset" }
local s3 = defined.atuin_settings.run(ctx, {})
check("atuin_settings reset restores init.lua defaults",
  s3.reset == true and reloaded_cfg.split_direction == "horizontal" and reloaded_cfg.history_limit == 6 and reloaded_cfg.split_ratio == 0.65)

-- Offline atuin kv during settings save
intercept_exec = function(argv)
  if argv[2] == "kv" then return true, { ok = false, code = 1, stdout = "", stderr = "offline" } end
  return false
end
local off_res = defined.atuin_settings.run(ctx, { key = "split_side", value = "before" })
check("atuin_settings handles offline atuin kv gracefully", reloaded_cfg.split_side == "before" and off_res.kv_error ~= nil)
intercept_exec = nil
defined.atuin_settings.run(ctx, { reset = true })

-- 2. atuin_switch_harness & atuin_switch_profile with real agent-run KV + exhausted skip + override + invalid target
local profiles_tbl = {
  default = { chain = { { harness = "agy", model = "claude-sonnet-5-5-medium" }, { harness = "codex", model = "default" } } },
  fast = { chain = { { harness = "gemini", model = "gemini-2.5-flash" }, { harness = "codex", model = "default" } } },
}
local exhausted_tbl = {}
local _, p_err = a.kv_set(reloaded_cfg, "profiles", "E2E_PROFILES", "agent-run")
check("seed agent-run profiles in real atuin kv", p_err == nil, p_err)
local _, a_err = a.kv_set(reloaded_cfg, "active", "default", "agent-run")
check("seed agent-run active in real atuin kv", a_err == nil, a_err)

fake_json_decode = function(text)
  if text == "E2E_PROFILES" then return profiles_tbl end
  if text == "E2E_EXHAUSTED" then return exhausted_tbl end
  return nil
end

reset_ui()
pick_queue = { "__profile__" }
local sw1 = defined.atuin_switch_harness.run(ctx, { note = "e2e-note" })
local function expected_shell_path()
  local s = os.getenv("SHELL")
  if s and s ~= "" then
    local f = io.open(s, "r")
    if f then f:close(); return s end
  end
  for _, c in ipairs({ "/bin/bash", "/usr/bin/bash", "/bin/zsh", "/usr/bin/zsh", "/bin/sh" }) do
    local f = io.open(c, "r")
    if f then f:close(); return c end
  end
  return "/bin/sh"
end
local expected_shell = expected_shell_path()
check("atuin_switch_harness picker includes __profile__ and launches active agent-run profile head",
  last_pick_spec and last_pick_spec.items[1] and last_pick_spec.items[1].id == "__profile__"
  and sw1.harness == "agy" and sw1.profile == "default" and sw1.model == "claude-sonnet-5-5-medium"
  and last_split and last_split.layout.options.command[1] == expected_shell
  and last_split.layout.options.command[2] == "-lc"
  and last_split.layout.options.command[3] == "exec 'agy' '--model' 'claude-sonnet-5-5-medium'"
  and last_split.layout.options.env.REX_ATUIN_HANDOFF_KEY == "handoff/demo-app"
  and last_split.layout.options.env.REX_ATUIN_FROM_BLOCK == "blk-e2e")

-- Exhaust agy/* -> auto=true skips to codex
exhausted_tbl["agy/*"] = { ["until"] = (os.time() + 3600) * 1000 }
write_file("/home/tester/.cache/agent-run/exhausted.json", "E2E_EXHAUSTED")
reset_ui()
local sw2 = defined.atuin_switch_harness.run(ctx, { auto = true })
check("atuin_switch_harness auto=true skips exhausted harness",
  sw2.harness == "codex" and last_split.layout.options.command[3] == "exec 'codex'")
exhausted_tbl = {}

-- Explicit override wins
reset_ui()
local sw3 = defined.atuin_switch_harness.run(ctx, { harness = "opencode", target = "new_window" })
check("atuin_switch_harness explicit harness + new_window target",
  sw3.harness == "opencode" and sw3.mode == "new_window" and last_window ~= nil)

-- Invalid target errors cleanly
local ok_bad_target, err_bad_target = pcall(defined.atuin_switch_harness.run, ctx, { harness = "codex", target = "bogus" })
check("invalid target fails fast with clear error", not ok_bad_target and tostring(err_bad_target):find("invalid target", 1, true))

-- atuin_switch_profile interactive pick + unknown
reset_ui()
pick_queue = { "fast" }
local sp1 = defined.atuin_switch_profile.run(ctx, {})
check("atuin_switch_profile writes active to real atuin kv",
  sp1.profile == "fast" and a.kv_get(reloaded_cfg, "active", "agent-run") == "fast")
local sp_bad = defined.atuin_switch_profile.run(ctx, { profile = "missing" })
check("atuin_switch_profile reports unknown profile", sp_bad.message and sp_bad.message:find("unknown agent-run profile", 1, true))
fake_json_decode = nil

-- 3. atuin_handoff save + picker filter + resume
reset_ui()
defined.atuin_settings.run(ctx, { key = "split_ratio", value = "0.35" })
local ho_save = defined.atuin_handoff.run(ctx, { save = true, key = "handoff/e2e-roundtrip", note = "roundtrip" })
check("atuin_handoff save writes to real atuin kv", ho_save.saved == "handoff/e2e-roundtrip")
pick_queue = { "handoff/e2e-roundtrip" }
local ho_res = defined.atuin_handoff.run(ctx, {})
check("atuin_handoff picker excludes settings/overrides", (function()
  for _, it in ipairs(last_pick_spec.items) do
    if it.id == "settings/overrides" then return false end
  end
  return true
end)())
check("atuin_handoff resume opens split with synced ratio and env",
  ho_res.resumed == "handoff/e2e-roundtrip" and last_split and last_split.ratio == 0.35
  and last_split.layout.options.env.REX_ATUIN_HANDOFF_KEY == "handoff/e2e-roundtrip")
defined.atuin_settings.run(ctx, { reset = true })

-- 4. atuin_replay failed-only + paste vs split + empty dir
reset_ui()
pick_queue = { "1", "paste" }
local rp_paste = defined.atuin_replay.run(ctx, { failed = true })
check("atuin_replay failed-only paste", rp_paste.pasted == "go test ./..." and last_write and last_write.args and last_write.args.data == "go test ./...")
reset_ui()
pick_queue = { "1", "split" }
defined.atuin_replay.run(ctx, { failed = true })
check("atuin_replay failed-only split keeps pane open",
  last_split and last_split.layout.options.exit and last_split.layout.options.exit.on_completion == false)
active_cwd = empty_dir
pick_queue = { { nil, "cancelled" } }
defined.atuin_replay.run(ctx, {})
check("atuin_replay in an empty directory still offers the global search",
  last_pick_spec and #last_pick_spec.items == 1 and last_pick_spec.items[1].id == "__search__")
local rp_none = defined.atuin_replay.run(ctx, { global = true, query = "no-such-command-anywhere" })
check("atuin_replay with no match returns a friendly message, not an error",
  rp_none.message and rp_none.message:find("no matching Atuin history", 1, true))
active_cwd = demo_dir

-- 5. atuin_runbooks empty + bullet/description format
reset_ui()
local rb_empty = defined.atuin_runbooks.run(ctx, {})
check("atuin_runbooks empty store returns friendly message",
  rb_empty.message and rb_empty.message:find("no Atuin scripts found", 1, true))

intercept_exec = function(argv)
  if argv[2] == "scripts" and argv[3] == "list" then
    return true, {
      ok = true,
      code = 0,
      stdout = "Available scripts:\n- deploy-fleet [tags: ops,prod]\n  Description: Deploy fleet services\n",
      stderr = "",
    }
  end
  return false
end
reset_ui()
pick_queue = { "deploy-fleet" }
local rb_run = defined.atuin_runbooks.run(ctx, {})
check("atuin_runbooks parses bullet/description format and keeps pane open",
  rb_run.script == "deploy-fleet"
  and last_pick_spec.items[1].subtitle:find("Deploy fleet services", 1, true)
  and last_split and last_split.layout.options.exit.on_completion == false)
intercept_exec = nil

-- 6. atuin_threads empty + JSON + multi-line preview + exclude_subagents
reset_ui()
local th_empty = defined.atuin_threads.run(ctx, {})
check("atuin_threads empty store returns friendly message",
  th_empty.message and th_empty.message:find("no captured Atuin threads", 1, true))

local seen_threads_argv = nil
intercept_exec = function(argv)
  if argv[2] == "threads" and argv[3] == "list" then
    seen_threads_argv = argv
    return true, { ok = true, code = 0, stdout = "E2E_THREADS", stderr = "" }
  end
  return false
end
fake_json_decode = function(text)
  if text == "E2E_THREADS" then
    return {
      { atuin_id = "thr-e2e-1", harness = "codex", message_count = 7, cwd = demo_dir, preview = "first line\nsecond line\nthird line" },
    }
  end
  return nil
end
reset_ui()
local orig_pick = rex.ui.pick
local thread_pick_items = nil
rex.ui.pick = function(spec)
  if not thread_pick_items then thread_pick_items = spec.items end
  return orig_pick(spec)
end
pick_queue = { "thr-e2e-1", "__same__" }
local th_run = defined.atuin_threads.run(ctx, {})
local has_collapsed_title = false
for _, it in ipairs(thread_pick_items or {}) do
  -- A same-folder chat is offered as "Likely this pane? <title>".
  if it.id == "thr-e2e-1" and it.title:sub(-#"first line second line third line") == "first line second line third line" then
    has_collapsed_title = true
  end
end
check("atuin_threads JSON + multi-line preview collapsed + resume in start folder",
  th_run.thread_id == "thr-e2e-1"
  and has_collapsed_title
  and last_split and last_split.layout.options.command[1] == expected_shell
  and last_split.layout.options.command[2] == "-lc"
  and last_split.layout.options.command[3]:find("resume --print", 1, true)
  and last_split.layout.options.command[3]:find("'rex-atuin' 'atuin' 'thr-e2e-1'", 1, true)
  and last_split.layout.options.cwd == demo_dir)

reset_ui()
pick_queue = { "thr-e2e-1", "__fork__" }
local th_fork = defined.atuin_threads.run(ctx, {})
check("atuin_threads --fork spawns fork resume command",
  th_fork.thread_id == "thr-e2e-1" and th_fork.fork == true
  and last_split and last_split.layout.options.command[3]:find("'threads' 'resume' '--fork' 'thr-e2e-1'", 1, true))
rex.ui.pick = orig_pick
local has_excl = false
for _, flag in ipairs(seen_threads_argv or {}) do
  if flag == "--exclude-subagents" then has_excl = true end
end
check("atuin_threads passes --exclude-subagents when enabled", has_excl)
intercept_exec = nil
fake_json_decode = nil

-- 7. Minimal PATH binary resolution (resolve_bin fallback)
local resolved_called = nil
intercept_exec = function(argv)
  if argv[1] == "atuin-minpath" then
    return true, nil, "exec: \"atuin-minpath\": executable file not found in $PATH"
  elseif argv[1] == "/bin/test" and argv[2] == "-x" and argv[3] == "/home/tester/.atuin/bin/atuin-minpath" then
    return true, { ok = true, code = 0, stdout = "", stderr = "" }
  elseif argv[1] == "/home/tester/.atuin/bin/atuin-minpath" then
    resolved_called = argv[1]
    return true, { ok = true, code = 0, stdout = "No scripts found\n", stderr = "" }
  end
  return false
end
local min_cfg = config.merge({ atuin_bin = "atuin-minpath" })
local min_scripts = a.scripts_list(min_cfg)
check("minimal PATH resolves binary via ~/.atuin/bin fallback",
  resolved_called == "/home/tester/.atuin/bin/atuin-minpath" and #min_scripts == 0)
intercept_exec = nil

print(string.format("E2E_OK (%d/%d checks passed)", passed, passed))
