-- History replay, handoffs, scripts, settings, options and the recorder against a
-- fake Rex. Run: lua tests/actions_unit.lua <repo root> <scratch dir>
local ROOT, SCRATCH = arg[1], arg[2]
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path
os.execute("mkdir -p '" .. SCRATCH .. "'")

local passed = 0
local function check(name, cond, detail)
  if not cond then error("FAIL " .. name .. (detail ~= nil and (": " .. tostring(detail)) or ""), 0) end
  passed = passed + 1
  print("ok   " .. name)
end

local MULTI = "rsync -a --delete src/ dst/ \\\n  --dry-run"
local defined, logs, binds = {}, {}, {}
local kv, kv_error = {}, nil
local history, history_result = "0\tt\t1s\t" .. MULTI .. "\0" .. "1\tt\t1s\techo\ttab\0", nil
local scripts_result, cat = nil, {}
local calls, proc, missing_dirs, process_cwd = 0, nil, {}, "/w/pane"
local search_argv, split, window, wrote, picks, last_pick = nil, nil, nil, nil, {}, nil

local function result(out) return { ok = true, code = 0, stdout = out or "", stderr = "" } end
local function failure(err, code) return { ok = false, code = code or 1, stdout = "", stderr = err or "" } end

local function exec(argv)
  calls = calls + 1
  local line = table.concat(argv, " ")
  if line:find(" search ", 1, true) then
    search_argv = line
    return history_result or result(history)
  end
  if argv[1] == "/bin/test" and missing_dirs[argv[3]] then return failure("") end
  if argv[1] == "/bin/cat" then return result(cat[argv[2]:match("[^/]+$")] or "") end
  if argv[2] == "scripts" then return scripts_result or result("No scripts found\n") end
  if argv[2] == "kv" then
    if kv_error then return failure(kv_error) end
    local ns = argv[5]
    if argv[3] == "set" then kv[ns .. ":" .. argv[7]] = argv[8] end
    if argv[3] == "delete" then kv[ns .. ":" .. argv[6]] = nil end
    if argv[3] == "get" then return result(kv[ns .. ":" .. argv[6]] or "") end
    if argv[3] == "list" then
      local keys = {}
      for k in pairs(kv) do
        if k:sub(1, #ns + 1) == ns .. ":" then keys[#keys + 1] = k:sub(#ns + 2) end
      end
      return result(table.concat(keys, "\n"))
    end
  end
  return result("")
end

_G.rex = {
  exec = exec,
  log = function(level, msg) logs[#logs + 1] = tostring(level) .. " " .. tostring(msg) end,
  bind = function(key, name) binds[key] = name end,
  action = function(spec) defined[spec.name] = spec end,
  call = function(method, a)
    if method == "com.superlogical.terminal.process" then
      local fg = { cwd = process_cwd }
      for k, v in pairs(proc or {}) do fg[k] = v end
      return { foreground = fg }
    end
    if method == "com.superlogical.terminal.write" then wrote = a.args.data end
    return {}
  end,
  layout = { block = function(spec) return spec end },
  session = {
    new_split = function(spec) split = spec.layout.options; return { block_ids = { "b" } } end,
    new_window = function(spec) window = spec.layout.options; return { block_ids = { "b" } } end,
  },
  ui = {
    pick = function(spec)
      last_pick = spec
      local v = table.remove(picks, 1)
      if v == nil then return nil, "cancelled" end
      return v
    end,
  },
}

local plugin = require("rex_atuin")
local atuin = require("rex_atuin.atuin")
local ctx = { session_id = "s", block_id = "b1" }
local function reset() split, window, wrote, picks, last_pick, search_argv = nil, nil, nil, {}, nil, nil end
local cfg = plugin.setup({ kv_handoff = true })
check("setup runs no command, so a slow Atuin can't stop init.lua", calls == 0, calls)
check("valid options log nothing", #logs == 0, logs[1])

-- History -------------------------------------------------------------------
local replay = defined.atuin_replay.run
reset()
picks = { "1", "split" }
replay(ctx, {})
check("a multi-line command runs whole", split and split.command[3] == MULTI, split and split.command[3])
reset()
picks = { "2", "split" }
replay(ctx, {})
check("a tab inside a command is kept", split.command[3] == "echo\ttab")
reset()
picks = { "1", "paste" }
local pasted = replay(ctx, {})
check("a multi-line paste is bracketed, so its newline does not run it", wrote == "\27[200~" .. MULTI .. "\27[201~" and pasted.pasted == MULTI, wrote)
check("the picker shows a multi-line command on one line", not last_pick.title:find("\n", 1, true))

reset()
replay(ctx, { query = "rsync" })
check("query alone searches this folder and says so", search_argv:find("--cwd /w/pane", 1, true) and last_pick.title == "Atuin History (/w/pane)", last_pick.title)
reset()
replay(ctx, { query = "rsync", global = true })
check("global searches everywhere and says so", not search_argv:find("--cwd", 1, true) and last_pick.title == "Atuin History (all)")

cfg._base.target = "new_window"
reset()
picks = { "1", "split" }
replay(ctx, {})
check("replay honours the target option", window ~= nil and split == nil and last_pick.items[1].title == "Run in a new window")
cfg._base.target = "split"

history_result = failure("", 1)
check("no match (exit 1, no output) is not an error", replay(ctx, { global = true }).message == "no matching Atuin history")
history_result = failure("database is locked")
local ok, err = pcall(replay, ctx, {})
check("an Atuin failure is shown, not called no history", not ok and tostring(err):find("database is locked", 1, true), err)
history_result = nil
scripts_result = failure("database is locked")
ok, err = pcall(defined.atuin_runbooks.run, ctx, {})
check("a scripts failure is shown, not called no scripts", not ok and tostring(err):find("database is locked", 1, true), err)
scripts_result = nil

-- Handoffs -------------------------------------------------------------------
reset()
ok, err = pcall(defined.atuin_handoff.run, ctx, { key = "handoff/typo" })
check("a missing handoff is an error, not an empty shell", not ok and tostring(err):find("handoff not found: handoff/typo", 1, true) and split == nil, err)
kv["rex-atuin:handoff/x"] = "harness=codex\ncwd=/w/it's here\n"
defined.atuin_handoff.run(ctx, { key = "handoff/x", target = "same_pane" })
check("a same_pane handoff opens in the saved folder",
  wrote == "cd -- '/w/it'\\''s here' && export REX_ATUIN_HANDOFF_KEY='handoff/x' && 'codex'\r", wrote)

-- Quoting --------------------------------------------------------------------
-- What a shell makes of quoted text. fish also reads \\ and \' inside single quotes.
local function unquote(s, fish)
  local out, i, inside = {}, 1, false
  while i <= #s do
    local c, nxt = s:sub(i, i), s:sub(i + 1, i + 1)
    if c == "'" then
      inside = not inside
    elseif c == "\\" and (not inside or (fish and (nxt == "\\" or nxt == "'"))) then
      out[#out + 1] = nxt
      i = i + 1
    else
      out[#out + 1] = c
    end
    i = i + 1
  end
  return not inside and table.concat(out) or nil
end
for name, text in pairs({
  ["the resume script"] = require("rex_atuin.chats").RESUME_SCRIPT,
  ["backslashes and quotes"] = [[a\b\\c\'d'\]],
}) do
  local quoted = atuin.shell_quote(text)
  check("a POSIX shell reads " .. name .. " back whole", unquote(quoted, false) == text, quoted)
  check("fish reads " .. name .. " back whole", unquote(quoted, true) == text, quoted)
end

-- What a typed command lands in ----------------------------------------------
proc = { name = "node", script = "/x/bin/claude" }
reset()
ok, err = pcall(defined.atuin_handoff.run, ctx, { key = "handoff/x", target = "same_pane" })
check("same_pane types nothing into a running agent", not ok and wrote == nil and tostring(err):find("running claude", 1, true), err)
for _, fg in ipairs({ { name = "zsh", argv0 = "-zsh" }, { name = "bash", argv0 = "/bin/bash" }, { name = "rex" }, { name = "atuin" } }) do
  proc = fg
  reset()
  defined.atuin_handoff.run(ctx, { key = "handoff/x", target = "same_pane" })
  check("same_pane types into " .. fg.name, wrote ~= nil)
end
proc = nil
reset()
picks = { "2", "split" }
replay(ctx, { target = "same_pane" })
check("a tab in a same_pane command is pasted, not typed as completion",
  wrote:sub(1, 6) == "\27[200~" and wrote:find("echo\ttab", 1, true) and wrote:sub(-7) == "\27[201~\r", wrote)

-- A handoff whose folder isn't here -------------------------------------------
local home = os.getenv("HOME")
for _, case in ipairs({
  { "outside home", "/srv/none", "harness=codex\ncwd=/srv/none\n" },
  { "same home path", home .. "/nope", "harness=codex\ncwd=" .. home .. "/nope\nhome_relative=1\nrelative_cwd=nope\n" },
}) do
  missing_dirs = { [case[2]] = true }
  kv["rex-atuin:handoff/gone"] = case[3]
  reset()
  ok, err = pcall(defined.atuin_handoff.run, ctx, { key = "handoff/gone" })
  check("a missing handoff folder is an error, not a pane in $HOME (" .. case[1] .. ")",
    not ok and split == nil and tostring(err):find("unavailable on this machine: " .. case[2], 1, true), err)
end
missing_dirs = {}
kv["rex-atuin:handoff/gone"] = nil

-- history_limit = 0 keeps commands out of synced KV -----------------------------
local function saved_text(opts, synced, fail_read)
  kv = { ["rex-atuin:settings/overrides"] = synced }
  plugin.setup(opts)
  local real_load = atuin.settings_load
  if fail_read then atuin.settings_load = function() return nil, "database is locked" end end
  defined.atuin_handoff.run(ctx, { save = true, key = "handoff/s", note = "n" })
  atuin.settings_load = real_load
  return kv["rex-atuin:handoff/s"]
end
check("a handoff includes recent commands by default", saved_text({ kv_handoff = true }):find("rsync", 1, true))
check("a synced 0 leaves commands out", not saved_text({ kv_handoff = true }, '{"history_limit":0}'):find("rsync", 1, true))
check("a synced value can't raise init.lua's 0", not saved_text({ kv_handoff = true, history_limit = 0 }, '{"history_limit":12}'):find("rsync", 1, true))
local unread = saved_text({ kv_handoff = true }, '{"history_limit":0}', true)
check("unreadable settings leave commands out, and the rest is saved", not unread:find("rsync", 1, true) and unread:find("note=n", 1, true), unread)
-- A history search that fails still saves the handoff, but says why its commands are missing.
logs = {}
history_result = failure("database is locked")
local no_history = saved_text({ kv_handoff = true })
history_result = nil
check("a failed history search still saves the handoff", no_history and no_history:find("note=n", 1, true) and not no_history:find("## Recent Commands", 1, true), no_history)
local said = false
for _, line in ipairs(logs) do
  if line:find("without recent commands", 1, true) and line:find("database is locked", 1, true) then said = true end
end
check("a failed history search is logged, not dropped silently", said, logs[1])
kv = {}

-- One `atuin kv set` argument can't pass Linux's 128 KiB limit: the oldest commands go first.
local long = {}
for i = 1, 1000 do long[i] = { exit = 0, command = "cmd-" .. i .. " " .. ("x"):rep(300) } end
local big = atuin.build_handoff_payload({ history_limit = 1000 }, { cwd = "/w", note = ("n"):rep(5000), history = long })
check("a long history still fits one argument", #big < 131072, #big)
check("the newest commands are the ones kept, in order", big:find("cmd%-999 .*cmd%-1000 ") and not big:find("cmd-1 ", 1, true))

-- A harness given only a label runs its own name, when opened from a handoff too.
plugin.setup({ kv_handoff = true, harnesses = { claude = { label = "My Claude" } } })
kv["rex-atuin:handoff/label"] = "harness=claude\ncwd=/w/pane\n"
reset()
defined.atuin_handoff.run(ctx, { key = "handoff/label" })
check("a handoff to a harness without cmd starts that agent, not a bare shell",
  split.command and split.command[3] == "exec 'claude'", split.command and split.command[3])
kv = {}

-- Row limits ---------------------------------------------------------------------
for given, sent in pairs({ [-5] = "1", [0] = "1", [5000] = "1900", [7] = "7" }) do
  replay(ctx, { limit = given })
  check("limit " .. given .. " asks Atuin for " .. sent, search_argv:find("--limit " .. sent .. " ", 1, true), search_argv)
end

-- Scripts ------------------------------------------------------------------------
scripts_result = result("Available scripts:\n- two words [tags: ops, prod]\n  Description: first line\nsecond line\n- plain\n")
local scripts = atuin.scripts_list(cfg)
check("script names keep their spaces and a description's second line is no script",
  #scripts == 2 and scripts[1].name == "two words" and scripts[1].description:find("second line", 1, true) and scripts[2].name == "plain", scripts[1] and scripts[1].name)
scripts_result = nil

-- A timed-out command --------------------------------------------------------------
scripts_result = { ok = false, timed_out = true, code = -1, stdout = "[{\"title\":\"private chat\"", stderr = "" }
local _, terr = atuin.scripts_list(cfg)
check("a timeout is named, without the partial output", terr == "timed out after 15s", terr)
scripts_result = nil

-- Two machines sharing synced settings ----------------------------------------
local cfg_a = plugin.setup({ kv_handoff = true })
local settings_a = defined.atuin_settings.run
local cfg_b = plugin.setup({ kv_handoff = true })
local settings_b = defined.atuin_settings.run
settings_a(ctx, { key = "target", value = "new_window" })
settings_b(ctx, { key = "split_side", value = "before" })
check("a synced setting reaches the other machine", cfg_b.target == "new_window")
settings_a(ctx, { reset = true })
settings_b(ctx, { key = "split_side", value = "before" })
check("a reset reaches the other machine and is not undone by it",
  cfg_b.target == "split" and not kv["rex-atuin:settings/overrides"]:find("target", 1, true), kv["rex-atuin:settings/overrides"])
settings_a(ctx, { key = "target", value = "new_window" })
kv_error = "atuin offline"
local real_save, saves = atuin.settings_save, 0
atuin.settings_save = function(...) saves = saves + 1; return real_save(...) end
local off = settings_a(ctx, { key = "split_ratio", value = "0.35" })
atuin.settings_save = real_save
kv_error = nil
check("unreadable settings keep the current ones and are not overwritten",
  cfg_a.target == "new_window" and cfg_a.split_ratio == 0.35 and saves == 0 and off.kv_error:find("atuin offline", 1, true), off.kv_error)

-- A settings change made while the picker is open, and by a newer plugin version
kv["rex-atuin:settings/overrides"] = '{"future_option":"x"}'
local real_pick = rex.ui.pick
rex.ui.pick = function()
  kv["rex-atuin:settings/overrides"] = '{"future_option":"x","split_side":"before"}'
  return "vertical"
end
settings_a(ctx, { key = "split_direction" })
rex.ui.pick = real_pick
local stored = kv["rex-atuin:settings/overrides"]
check("saving one setting keeps the others",
  stored:find('"split_side":"before"', 1, true) and stored:find('"future_option":"x"', 1, true) and stored:find('"split_direction":"vertical"', 1, true), stored)
-- #46: a save that read before another's write puts back an older all-in-one value.
kv["rex-atuin:settings/overrides"] = '{"split_ratio":0.65}'
local after = atuin.settings_load(cfg_a)
check("a save made from an older read cannot drop another setting",
  after.split_direction == "vertical" and after.split_ratio == 0.65, after.split_direction)
local real_set, real_reset = atuin.settings_save, atuin.settings_reset
atuin.settings_save = function() return nil, "database is locked" end
atuin.settings_reset = atuin.settings_save
local unsaved = settings_a(ctx, { key = "target", value = "new_window" })
local unreset = settings_a(ctx, { reset = true })
atuin.settings_save, atuin.settings_reset = real_set, real_reset
check("a failed save or reset says so in its message",
  unsaved.message:find("not saved: database is locked", 1, true) and unreset.message:find("not saved: database is locked", 1, true), unsaved.message)
kv = {}

-- Options -----------------------------------------------------------------------
logs = {}
local bad = plugin.setup({ target = "tab", split_ratio = 50, targt = "split", search_limit = 10, keys = { atuin_handoff = "ctrl+x", atuin_threads = "ctrl+y" } })
local text = table.concat(logs, "\n")
check("a bad option falls back to its default and is logged", bad.target == "split" and text:find("invalid target: tab", 1, true), text)
check("an unknown option is logged", text:find("unknown option: targt", 1, true) and not text:find("search_limit", 1, true), text)
check("a key for a disabled action is logged", text:find("atuin_handoff does nothing", 1, true) and not text:find("atuin_threads", 1, true) and binds["ctrl+y"] == "atuin_threads", text)
check("ratios above 1 are percentages", bad.split_ratio == 0.5)

-- A mistyped option costs only that option: setup() still returns, and every action runs.
logs = {}
local shaped = plugin.setup({
  kv_handoff = true, harnesses = { codex = "codex --yolo", mine = { cmd = "mine --flag" }, ok = { cmd = { "ok", "--go" } } },
  keys = "ctrl+alt+a", harness_order = "claude", chat_days = "abc", picker_rows = "lots", atuin_bin = 42,
})
text = table.concat(logs, "\n")
check("a harness that is not a table of words is ignored and logged",
  shaped.harnesses.codex.cmd[1] == "codex" and shaped.harnesses.mine == nil and shaped.harnesses.ok.cmd[2] == "--go"
    and text:find("invalid harness codex", 1, true) and text:find("invalid harness mine", 1, true), text)
check("keys that are not a table bind nothing and are logged", next(shaped.keys) == nil and text:find("invalid keys", 1, true), text)
check("wrongly typed options keep their defaults and are logged",
  shaped.harness_order[1] == "claude" and shaped.chat_days == 30 and shaped.picker_rows == 400 and shaped.atuin_bin == (os.getenv("REX_ATUIN_BIN") or "atuin")
    and text:find("invalid harness_order", 1, true) and text:find("invalid chat_days", 1, true) and text:find("invalid picker_rows", 1, true) and text:find("invalid atuin_bin", 1, true), text)
logs = {}
local not_bool = plugin.setup({ kv_handoff = "false", keys = { atuin_threads = 7 } })
text = table.concat(logs, "\n")
check("kv_handoff must be a real boolean, and a key must be text", not_bool.kv_handoff == false and not_bool.keys.atuin_threads == nil
  and text:find("invalid kv_handoff", 1, true) and text:find("invalid key for atuin_threads", 1, true), text)
check("history_limit has an upper bound", require("rex_atuin.config").validate_setting("history_limit", "1e20") == nil
  and require("rex_atuin.config").validate_setting("history_limit", "1000") == 1000)
plugin.setup({ kv_handoff = true })

-- Refused before anything is saved or asked
reset()
kv = {}
local okb, errb = pcall(defined.atuin_switch_harness.run, ctx, { harness = "codex", target = "bogus" })
check("a bad target is refused before the handoff is saved", not okb and tostring(errb):find("invalid target", 1, true) and next(kv) == nil, errb)
okb, errb = pcall(defined.atuin_switch_harness.run, ctx, { harness = "typo" })
check("an unknown harness is an error, not a picker", not okb and tostring(errb):find("unknown harness: typo", 1, true) and last_pick == nil, errb)
for _, how in ipairs({ { save = true }, { delete = true }, {} }) do
  how.key = "settings/overrides"
  okb, errb = pcall(defined.atuin_handoff.run, ctx, how)
  check("the synced settings key is not a handoff key (" .. (how.save and "save" or how.delete and "delete" or "open") .. ")",
    not okb and tostring(errb):find("holds the synced settings", 1, true), errb)
end
reset()
okb, errb = pcall(defined.atuin_threads.run, ctx, { id = "abc123def", fork = true, harness = "codex" })
check("fork with harness is refused before any lookup", not okb and tostring(errb):find("cannot combine fork", 1, true), errb)
rex.ui.pick = function() return nil, "unsupported" end
okb, errb = pcall(replay, ctx, {})
check("a picker Rex can't show says which one and why", not okb and tostring(errb):find("pick history failed: unsupported", 1, true), errb)
rex.ui.pick = function(spec)
  last_pick = spec
  local v = table.remove(picks, 1)
  if v == nil then return nil, "cancelled" end
  return v
end
reset()
picks = {}
replay(ctx, {})
check("history lists the newest command first", last_pick.items[2].id == "2" and last_pick.items[3].id == "1", last_pick.items[2].id)

-- Never github-copilot/* from an agent-run profile
cat["exhausted.json"] = "{}"
local entry = atuin.agent_run_first_entry({ chain = { { harness = "opencode", model = "GitHub-Copilot/x" }, { harness = "codex", model = "default" } } })
check("github-copilot models are skipped", entry and entry.harness == "codex")

-- Text cut to a length never splits a UTF-8 character
check("clip keeps whole characters", atuin.clip("ab\195\169", 3) == "ab" and atuin.clip("ab\195\169", 4) == "ab\195\169" and atuin.clip("abc", 2) == "ab")

-- recorder.lua ------------------------------------------------------------------
local handlers, timers, delays, sweeps, sweep_fails = {}, {}, {}, 0, false
local real_time, clock = os.time, 1000
os.time = function(t) return t and real_time(t) or clock end -- luacheck: ignore 122
rex.on = function(event, fn) handlers[event] = fn end
rex.after = function(delay, fn) timers[#timers + 1], delays[#delays + 1] = fn, delay end
require("rex_atuin.links").sweep = function()
  sweeps = sweeps + 1
  if sweep_fails then error("boom") end
end
dofile(ROOT .. "/recorder.lua")
handlers["block_closed"]()
handlers["terminal.title_changed"]()
check("the recorder folds a burst of events into one sweep", #timers == 1)
sweep_fails = true
timers[1]()
handlers["session_view_changed"]()
check("the recorder keeps going after a failed sweep", sweeps == 1 and #timers == 2)
sweep_fails = false
clock = clock + 2
timers[2]()
for _ = 1, 100 do handlers["terminal.title_changed"]() end
check("an animated title sweeps every 30s, not constantly", #timers == 3 and delays[3] == 30, delays[3])
clock = clock + 5
handlers["block_closed"]()
check("a closing pane still sweeps within 2s", #timers == 4 and delays[4] == 2, delays[4])
timers[4]()
timers[3]()
check("the overtaken title sweep does not run again", sweeps == 3, sweeps)
os.time = real_time -- luacheck: ignore 122

print(string.format("ACTIONS_UNIT_OK (%d checks)", passed))
