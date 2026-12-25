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
local search_argv, split, window, wrote, picks, last_pick = nil, nil, nil, nil, {}, nil

local function result(out) return { ok = true, code = 0, stdout = out or "", stderr = "" } end
local function failure(err, code) return { ok = false, code = code or 1, stdout = "", stderr = err or "" } end

local function exec(argv)
  local line = table.concat(argv, " ")
  if line:find(" search ", 1, true) then
    search_argv = line
    return history_result or result(history)
  end
  if argv[1] == "/bin/cat" then return result(cat[argv[2]:match("[^/]+$")] or "") end
  if argv[2] == "scripts" then return scripts_result or result("No scripts found\n") end
  if argv[2] == "kv" then
    if kv_error then return failure(kv_error) end
    local ns = argv[5]
    if argv[3] == "set" then kv[ns .. ":" .. argv[7]] = argv[8] end
    if argv[3] == "delete" then kv[ns .. ":" .. argv[6]] = nil end
    if argv[3] == "get" then return result(kv[ns .. ":" .. argv[6]] or "") end
  end
  return result("")
end

_G.rex = {
  exec = exec,
  log = function(level, msg) logs[#logs + 1] = tostring(level) .. " " .. tostring(msg) end,
  bind = function(key, name) binds[key] = name end,
  action = function(spec) defined[spec.name] = spec end,
  call = function(method, a)
    if method == "com.superlogical.terminal.process" then return { foreground = { cwd = "/w/pane" } } end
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
kv = {}

-- Options -----------------------------------------------------------------------
logs = {}
local bad = plugin.setup({ target = "tab", split_ratio = 50, targt = "split", search_limit = 10, keys = { atuin_handoff = "ctrl+x", atuin_threads = "ctrl+y" } })
local text = table.concat(logs, "\n")
check("a bad option falls back to its default and is logged", bad.target == "split" and text:find("invalid target: tab", 1, true), text)
check("an unknown option is logged", text:find("unknown option: targt", 1, true) and not text:find("search_limit", 1, true), text)
check("a key for a disabled action is logged", text:find("atuin_handoff does nothing", 1, true) and not text:find("atuin_threads", 1, true) and binds["ctrl+y"] == "atuin_threads", text)
check("ratios above 1 are percentages", bad.split_ratio == 0.5)

-- Never github-copilot/* from an agent-run profile
cat["exhausted.json"] = "{}"
local entry = atuin.agent_run_first_entry({ chain = { { harness = "opencode", model = "GitHub-Copilot/x" }, { harness = "codex", model = "default" } } })
check("github-copilot models are skipped", entry and entry.harness == "codex")

-- Text cut to a length never splits a UTF-8 character
check("clip keeps whole characters", atuin.clip("ab\195\169", 3) == "ab" and atuin.clip("ab\195\169", 4) == "ab\195\169" and atuin.clip("abc", 2) == "ab")

-- recorder.lua ------------------------------------------------------------------
local handlers, timers, sweeps, sweep_fails = {}, {}, 0, false
rex.on = function(event, fn) handlers[event] = fn end
rex.after = function(_, fn) timers[#timers + 1] = fn end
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

print(string.format("ACTIONS_UNIT_OK (%d checks)", passed))
